package com.agvoice.android.core

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class GeminiLiveProtocolTest {
    @Test
    fun transcribeLiveSetupUsesTextModalitySmartModeManualVadAndVocab() {
        val json = GeminiLiveProtocol.encodeSetupMessage(
            modelId = "gemini-transcribe-live-1",
            mode = TranscriptionMode.SMART_CLEANUP,
            customVocabulary = "Antigravity Kubernetes SwiftUI",
            useManualVAD = true
        )
        val obj = JSONObject(json)
        val setup = obj.getJSONObject("setup")
        assertEquals("models/gemini-transcribe-live-1", setup.getString("model"))
        assertFalse(setup.has("systemInstruction"))

        val genCfg = setup.getJSONObject("generationConfig")
        val modalities = genCfg.getJSONArray("responseModalities")
        assertEquals(1, modalities.length())
        assertEquals("TEXT", modalities.getString(0))

        val aad = setup.getJSONObject("realtimeInputConfig").getJSONObject("automaticActivityDetection")
        assertTrue(aad.getBoolean("disabled"))

        val trans = setup.getJSONObject("inputAudioTranscription")
        assertEquals("SMART", trans.getString("mode"))
        val vocab = trans.getJSONArray("customVocabulary")
        assertEquals(3, vocab.length())
        assertEquals("Antigravity", vocab.getString(0))
        assertEquals("Kubernetes", vocab.getString(1))
        assertEquals("SwiftUI", vocab.getString(2))
    }

    @Test
    fun conversationalLiveModelSetupUsesAudioModality() {
        val json = GeminiLiveProtocol.encodeSetupMessage(
            modelId = "gemini-2.5-flash-native-audio-preview-09-2025",
            mode = TranscriptionMode.SMART_CLEANUP
        )
        val setup = JSONObject(json).getJSONObject("setup")
        val modalities = setup.getJSONObject("generationConfig").getJSONArray("responseModalities")
        assertEquals("AUDIO", modalities.getString(0))
        assertTrue(setup.has("systemInstruction"))
    }

    @Test
    fun encodeAudioChunkProducesBase64PcmPayload() {
        val json = GeminiLiveProtocol.encodeAudioChunk(byteArrayOf(1, 2, 3, 4))
        val audio = JSONObject(json).getJSONObject("realtimeInput").getJSONObject("audio")
        assertEquals("audio/pcm;rate=16000", audio.getString("mimeType"))
        assertEquals("AQIDBA==", audio.getString("data"))
    }

    @Test
    fun parseInterimFinalAndTurnCompleteEvents() {
        assertEquals(
            GeminiLiveEvent.SetupComplete,
            GeminiLiveProtocol.parseServerMessage("""{"setupComplete":{}}""")
        )
        assertEquals(
            GeminiLiveEvent.InterimInputTranscription("halo te"),
            GeminiLiveProtocol.parseServerMessage("""{"serverContent":{"interimInputTranscription":{"text":"halo te"}}}""")
        )
        assertEquals(
            GeminiLiveEvent.FinalInputTranscription("Halo tes live."),
            GeminiLiveProtocol.parseServerMessage("""{"serverContent":{"inputTranscription":{"text":"Halo tes live."}}}""")
        )
        assertEquals(
            GeminiLiveEvent.TurnComplete,
            GeminiLiveProtocol.parseServerMessage("""{"serverContent":{"generationComplete":true}}""")
        )
        assertEquals(
            GeminiLiveEvent.TurnComplete,
            GeminiLiveProtocol.parseServerMessage("""{"serverContent":{"turnComplete":true}}""")
        )
        assertEquals(
            GeminiLiveEvent.Error("Invalid API key"),
            GeminiLiveProtocol.parseServerMessage("""{"error":{"code":400,"message":"Invalid API key"}}""")
        )
    }

    @Test
    fun parseDiscoveredModelsRanksTranscribeLiveFirst() {
        val sample = """
        {
          "models": [
            {
              "name": "models/gemini-2.5-flash-native-audio-preview-09-2025",
              "displayName": "Gemini 2.5 Flash Native Audio",
              "supportedGenerationMethods": ["bidiGenerateContent"]
            },
            {
              "name": "models/gemini-transcribe-live-1",
              "displayName": "Gemini Transcribe Live 1",
              "supportedGenerationMethods": ["bidiGenerateContent"]
            },
            {
              "name": "models/gemini-2.5-flash",
              "displayName": "Gemini 2.5 Flash",
              "supportedGenerationMethods": ["generateContent"]
            }
          ]
        }
        """.trimIndent()

        val discovered = GeminiLiveProtocol.parseDiscoveredModels(sample)
        assertEquals(2, discovered.liveModels.size)
        assertEquals("gemini-transcribe-live-1", discovered.liveModels.first().modelId)
        assertTrue(discovered.cleanupModels.any { it.modelId == "gemini-2.5-flash" })
    }
}
