package com.agvoice.android.core

import org.json.JSONArray
import org.json.JSONObject
import java.util.Base64

sealed class GeminiLiveEvent {
    data object SetupComplete : GeminiLiveEvent()
    data class InterimInputTranscription(val text: String) : GeminiLiveEvent()
    data class FinalInputTranscription(val text: String) : GeminiLiveEvent()
    data object TurnComplete : GeminiLiveEvent()
    data class Error(val message: String) : GeminiLiveEvent()
    data object Ignored : GeminiLiveEvent()
}

data class GeminiModelInfo(
    val modelId: String,
    val displayName: String
)

data class GeminiDiscoveredModels(
    val liveModels: List<GeminiModelInfo>,
    val cleanupModels: List<GeminiModelInfo>
)

object GeminiLiveProtocol {
    const val DEFAULT_LIVE_MODEL_ID = "gemini-transcribe-live-1"
    const val DEFAULT_CLEANUP_MODEL_ID = "gemini-3.5-flash-lite"

    fun normalizeModelResourceName(modelId: String): String {
        val trimmed = modelId.trim()
        return if (trimmed.startsWith("models/")) trimmed else "models/$trimmed"
    }

    fun stripModelsPrefix(name: String): String =
        if (name.startsWith("models/")) name.removePrefix("models/") else name

    fun isTranscribeLiveModel(modelId: String): Boolean =
        modelId.lowercase().contains("transcribe")

    fun parseCustomVocabulary(raw: String): List<String> {
        val hasDelimiters = raw.contains(',') || raw.contains('\n') || raw.contains(';')
        val pieces = raw.split(',', ';', '\n')
        val terms = mutableListOf<String>()
        for (piece in pieces) {
            val trimmed = piece.trim()
            if (trimmed.isEmpty()) continue
            if (!hasDelimiters) {
                terms.addAll(trimmed.split(Regex("\\s+")).filter { it.isNotEmpty() })
            } else {
                terms.add(trimmed)
            }
        }
        return terms.take(1000)
    }

    fun encodeSetupMessage(
        modelId: String,
        mode: TranscriptionMode = TranscriptionMode.SMART_CLEANUP,
        customVocabulary: String = "",
        useManualVAD: Boolean = true
    ): String {
        val isTranscribe = isTranscribeLiveModel(modelId)
        val vocabTerms = parseCustomVocabulary(customVocabulary)

        val transcriptionConfig = JSONObject().apply {
            put("languageCodes", JSONArray())
            if (isTranscribe) {
                put("mode", if (mode == TranscriptionMode.VERBATIM) "VERBATIM" else "SMART")
            }
            if (vocabTerms.isNotEmpty()) {
                put("customVocabulary", JSONArray(vocabTerms))
            }
        }

        val generationConfig = JSONObject().apply {
            put("responseModalities", JSONArray(listOf(if (isTranscribe) "TEXT" else "AUDIO")))
        }

        val setup = JSONObject().apply {
            put("model", normalizeModelResourceName(modelId))
            put("generationConfig", generationConfig)
            put("inputAudioTranscription", transcriptionConfig)

            if (useManualVAD) {
                put(
                    "realtimeInputConfig",
                    JSONObject().put(
                        "automaticActivityDetection",
                        JSONObject().put("disabled", true)
                    )
                )
            }

            if (!isTranscribe) {
                put(
                    "systemInstruction",
                    JSONObject().put(
                        "parts",
                        JSONArray().put(
                            JSONObject().put(
                                "text",
                                "You are a silent transcription listener. Remain silent and do not generate spoken responses."
                            )
                        )
                    )
                )
            }
        }

        return JSONObject().put("setup", setup).toString()
    }

    fun encodeActivityStart(): String =
        JSONObject()
            .put("realtimeInput", JSONObject().put("activityStart", JSONObject()))
            .toString()

    fun encodeActivityEnd(): String =
        JSONObject()
            .put("realtimeInput", JSONObject().put("activityEnd", JSONObject()))
            .toString()

    fun encodeAudioChunk(pcmData: ByteArray): String {
        val encoded = Base64.getEncoder().encodeToString(pcmData)
        return JSONObject()
            .put(
                "realtimeInput",
                JSONObject().put(
                    "audio",
                    JSONObject()
                        .put("mimeType", "audio/pcm;rate=16000")
                        .put("data", encoded)
                )
            )
            .toString()
    }

    fun encodeAudioStreamEnd(): String =
        JSONObject()
            .put("realtimeInput", JSONObject().put("audioStreamEnd", true))
            .toString()

    fun parseServerMessage(jsonText: String): GeminiLiveEvent? {
        val obj = try {
            JSONObject(jsonText)
        } catch (_: Exception) {
            return null
        }

        obj.optJSONObject("error")?.let { errObj ->
            val msg = errObj.optString("message").ifBlank { "Gemini Live API error" }
            return GeminiLiveEvent.Error(msg)
        }

        if (obj.has("setupComplete") || obj.has("setup_complete")) {
            return GeminiLiveEvent.SetupComplete
        }

        val serverContent = obj.optJSONObject("serverContent") ?: obj.optJSONObject("server_content")
        if (serverContent != null) {
            val interim = serverContent.optJSONObject("interimInputTranscription")
                ?: serverContent.optJSONObject("interim_input_transcription")
            if (interim != null && interim.has("text")) {
                return GeminiLiveEvent.InterimInputTranscription(interim.optString("text", ""))
            }

            val finalTrans = serverContent.optJSONObject("inputTranscription")
                ?: serverContent.optJSONObject("input_transcription")
            if (finalTrans != null) {
                return GeminiLiveEvent.FinalInputTranscription(finalTrans.optString("text", ""))
            }

            val isTurnComplete = serverContent.optBoolean("turnComplete", false) ||
                serverContent.optBoolean("turn_complete", false) ||
                serverContent.optBoolean("generationComplete", false) ||
                serverContent.optBoolean("generation_complete", false)
            if (isTurnComplete) {
                return GeminiLiveEvent.TurnComplete
            }
        }

        return GeminiLiveEvent.Ignored
    }

    fun parseDiscoveredModels(jsonText: String): GeminiDiscoveredModels {
        val obj = try {
            JSONObject(jsonText)
        } catch (_: Exception) {
            return GeminiDiscoveredModels(emptyList(), emptyList())
        }

        val modelsArray = obj.optJSONArray("models")
            ?: return GeminiDiscoveredModels(emptyList(), emptyList())

        val live = mutableListOf<GeminiModelInfo>()
        val cleanup = mutableListOf<GeminiModelInfo>()

        for (i in 0 until modelsArray.length()) {
            val m = modelsArray.optJSONObject(i) ?: continue
            val rawName = m.optString("name", "")
            if (rawName.isBlank()) continue
            val modelId = stripModelsPrefix(rawName)
            val displayName = m.optString("displayName", modelId).ifBlank { modelId }
            val methodsArr = m.optJSONArray("supportedGenerationMethods")
            val methods = mutableSetOf<String>()
            if (methodsArr != null) {
                for (j in 0 until methodsArr.length()) {
                    methodsArr.optString(j)?.let { methods.add(it) }
                }
            }

            if (methods.contains("bidiGenerateContent")) {
                live.add(GeminiModelInfo(modelId = modelId, displayName = "$displayName ($modelId)"))
            }
            if (methods.contains("generateContent")) {
                val lower = modelId.lowercase()
                val isGeminiTextAudioModel = lower.startsWith("gemini-") &&
                    !lower.contains("tts") &&
                    !lower.contains("image") &&
                    !lower.contains("imagen") &&
                    !lower.contains("veo") &&
                    !lower.contains("embedding") &&
                    !lower.contains("aqa") &&
                    !lower.contains("transcribe") &&
                    !lower.contains("live") &&
                    !lower.contains("robotics")
                if (isGeminiTextAudioModel) {
                    cleanup.add(GeminiModelInfo(modelId = modelId, displayName = "$displayName ($modelId)"))
                }
            }
        }

        live.sortByDescending { livePriorityScore(it.modelId) }
        cleanup.sortByDescending { cleanupPriorityScore(it.modelId) }

        return GeminiDiscoveredModels(liveModels = live, cleanupModels = cleanup)
    }

    private fun livePriorityScore(id: String): Int {
        val lower = id.lowercase()
        var score = 0
        if (lower.contains("transcribe-live")) score += 120
        else if (lower.contains("transcribe")) score += 100
        if (lower.contains("gemini-4")) score += 50
        else if (lower.contains("gemini-3")) score += 40
        else if (lower.contains("gemini-2.5")) score += 30
        else if (lower.contains("gemini-2.0")) score += 20
        if (lower.contains("native-audio") || lower.contains("live")) score += 15
        if (lower.contains("flash")) score += 10
        if (lower.contains("translate")) score -= 50
        return score
    }

    private fun cleanupPriorityScore(id: String): Int {
        val lower = id.lowercase()
        var score = 0
        if (lower.contains("3.5-flash-lite")) score += 120
        else if (lower.contains("3.1-flash-lite")) score += 110
        else if (lower.contains("flash-lite")) score += 100
        else if (lower.contains("3.6-flash")) score += 90
        else if (lower.contains("3.8-flash")) score += 80
        else if (lower.contains("gemini-4")) score += 70
        else if (lower.contains("gemini-3")) score += 60
        else if (lower.contains("gemini-2.5")) score += 40
        if (lower.contains("flash")) score += 15
        if (lower.contains("pro")) score -= 20
        if (lower.contains("preview") || lower.contains("exp")) score -= 5
        return score
    }

    fun buildTextCleanupPrompt(
        rawTranscript: String,
        mode: TranscriptionMode,
        customVocabulary: String
    ): String {
        val parts = mutableListOf<String>()
        when (mode) {
            TranscriptionMode.SMART_CLEANUP -> parts.add(
                """Clean up this raw speech-to-text transcript. Preserve the speaker's exact language and natural Indonesian-English phrasing. Remove verbal fillers ("eee", "eh", "anu", "umm", "uh"), false starts, and repetitions. Fix punctuation, capitalization, and obvious ASR mishearings."""
            )
            TranscriptionMode.FORMAL -> parts.add(
                """Rewrite this speech-to-text transcript into clear, polite, well-structured professional prose suitable for an email or formal workplace message, keeping the speaker's primary language (Indonesian or English) and complete meaning."""
            )
            TranscriptionMode.VERBATIM -> parts.add(
                "Fix only basic punctuation and capitalization in this transcript without changing the words."
            )
        }

        val vocab = customVocabulary.trim()
        if (vocab.isNotEmpty()) {
            parts.add("Correct spelling of these domain terms or names if referenced: $vocab.")
        }

        parts.add("Output ONLY the final cleaned text with no quotes, preamble, or commentary.\n\nTranscript:\n$rawTranscript")
        return parts.joinToString("\n\n")
    }
}
