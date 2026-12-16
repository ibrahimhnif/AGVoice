package com.agvoice.android.data

import android.content.Context
import android.content.SharedPreferences
import androidx.security.crypto.EncryptedSharedPreferences
import androidx.security.crypto.MasterKey
import com.agvoice.android.core.GeminiLiveProtocol
import com.agvoice.android.core.TranscriptionMode
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONArray
import org.json.JSONObject

data class HistoryItem(
    val id: String,
    val text: String,
    val mode: TranscriptionMode,
    val timestampMs: Long,
    val durationSeconds: Double
)

data class AppSettingsSnapshot(
    val apiKey: String = "",
    val mode: TranscriptionMode = TranscriptionMode.SMART_CLEANUP,
    val liveModelId: String = GeminiLiveProtocol.DEFAULT_LIVE_MODEL_ID,
    val cleanupModelId: String = GeminiLiveProtocol.DEFAULT_CLEANUP_MODEL_ID,
    val customVocabulary: String = "",
    val floatingPillEnabled: Boolean = false,
    val hapticFeedbackEnabled: Boolean = true,
    val autoSpaceEnabled: Boolean = true,
    val copyToClipboardFallback: Boolean = true,
    val autoSendEnabled: Boolean = false,
    val voiceSendTriggerEnabled: Boolean = true,
    val history: List<HistoryItem> = emptyList()
)

class AppSettings(context: Context) {
    private val appContext = context.applicationContext

    private val prefs: SharedPreferences =
        appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    private val securePrefs: SharedPreferences = createSecurePrefs(appContext)

    private val _snapshot = MutableStateFlow(loadSnapshot())
    val snapshot: StateFlow<AppSettingsSnapshot> = _snapshot.asStateFlow()

    var apiKey: String
        get() = securePrefs.getString(KEY_API_KEY, "").orEmpty()
        set(value) {
            securePrefs.edit().putString(KEY_API_KEY, value.trim()).apply()
            refresh()
        }

    var mode: TranscriptionMode
        get() = TranscriptionMode.fromRawValue(prefs.getString(KEY_MODE, null))
        set(value) {
            prefs.edit().putString(KEY_MODE, value.rawValue).apply()
            refresh()
        }

    var liveModelId: String
        get() = prefs.getString(KEY_LIVE_MODEL, null)?.takeIf { it.isNotBlank() }
            ?: GeminiLiveProtocol.DEFAULT_LIVE_MODEL_ID
        set(value) {
            prefs.edit().putString(KEY_LIVE_MODEL, value.trim()).apply()
            refresh()
        }

    var cleanupModelId: String
        get() = prefs.getString(KEY_CLEANUP_MODEL, null)?.takeIf { it.isNotBlank() }
            ?: GeminiLiveProtocol.DEFAULT_CLEANUP_MODEL_ID
        set(value) {
            prefs.edit().putString(KEY_CLEANUP_MODEL, value.trim()).apply()
            refresh()
        }

    var customVocabulary: String
        get() = prefs.getString(KEY_VOCAB, "").orEmpty()
        set(value) {
            prefs.edit().putString(KEY_VOCAB, value).apply()
            refresh()
        }

    var floatingPillEnabled: Boolean
        get() = prefs.getBoolean(KEY_FLOATING_PILL, false)
        set(value) {
            prefs.edit().putBoolean(KEY_FLOATING_PILL, value).apply()
            refresh()
        }

    var hapticFeedbackEnabled: Boolean
        get() = prefs.getBoolean(KEY_HAPTIC, true)
        set(value) {
            prefs.edit().putBoolean(KEY_HAPTIC, value).apply()
            refresh()
        }

    var autoSpaceEnabled: Boolean
        get() = prefs.getBoolean(KEY_AUTO_SPACE, true)
        set(value) {
            prefs.edit().putBoolean(KEY_AUTO_SPACE, value).apply()
            refresh()
        }

    var copyToClipboardFallback: Boolean
        get() = prefs.getBoolean(KEY_CLIPBOARD_FALLBACK, true)
        set(value) {
            prefs.edit().putBoolean(KEY_CLIPBOARD_FALLBACK, value).apply()
            refresh()
        }

    var autoSendEnabled: Boolean
        get() = prefs.getBoolean(KEY_AUTO_SEND, false)
        set(value) {
            prefs.edit().putBoolean(KEY_AUTO_SEND, value).apply()
            refresh()
        }

    var voiceSendTriggerEnabled: Boolean
        get() = prefs.getBoolean(KEY_VOICE_SEND_TRIGGER, true)
        set(value) {
            prefs.edit().putBoolean(KEY_VOICE_SEND_TRIGGER, value).apply()
            refresh()
        }

    fun addHistoryItem(text: String, mode: TranscriptionMode, durationSeconds: Double) {
        val trimmed = text.trim()
        if (trimmed.isEmpty()) return

        val current = loadHistory().toMutableList()
        current.add(
            0,
            HistoryItem(
                id = "${System.currentTimeMillis()}_${trimmed.hashCode()}",
                text = trimmed,
                mode = mode,
                timestampMs = System.currentTimeMillis(),
                durationSeconds = durationSeconds
            )
        )
        val capped = current.take(MAX_HISTORY_ITEMS)
        saveHistory(capped)
        refresh()
    }

    fun clearHistory() {
        prefs.edit().remove(KEY_HISTORY).apply()
        refresh()
    }

    private fun refresh() {
        _snapshot.value = loadSnapshot()
    }

    private fun loadSnapshot(): AppSettingsSnapshot = AppSettingsSnapshot(
        apiKey = apiKey,
        mode = mode,
        liveModelId = liveModelId,
        cleanupModelId = cleanupModelId,
        customVocabulary = customVocabulary,
        floatingPillEnabled = floatingPillEnabled,
        hapticFeedbackEnabled = hapticFeedbackEnabled,
        autoSpaceEnabled = autoSpaceEnabled,
        copyToClipboardFallback = copyToClipboardFallback,
        autoSendEnabled = autoSendEnabled,
        voiceSendTriggerEnabled = voiceSendTriggerEnabled,
        history = loadHistory()
    )

    private fun loadHistory(): List<HistoryItem> {
        val raw = prefs.getString(KEY_HISTORY, null) ?: return emptyList()
        return try {
            val arr = JSONArray(raw)
            val items = mutableListOf<HistoryItem>()
            for (i in 0 until arr.length()) {
                val obj = arr.optJSONObject(i) ?: continue
                val text = obj.optString("text", "")
                if (text.isBlank()) continue
                items.add(
                    HistoryItem(
                        id = obj.optString("id", "$i"),
                        text = text,
                        mode = TranscriptionMode.fromRawValue(obj.optString("mode", null)),
                        timestampMs = obj.optLong("timestampMs", 0L),
                        durationSeconds = obj.optDouble("durationSeconds", 0.0)
                    )
                )
            }
            items
        } catch (_: Exception) {
            emptyList()
        }
    }

    private fun saveHistory(items: List<HistoryItem>) {
        val arr = JSONArray()
        for (item in items) {
            arr.put(
                JSONObject()
                    .put("id", item.id)
                    .put("text", item.text)
                    .put("mode", item.mode.rawValue)
                    .put("timestampMs", item.timestampMs)
                    .put("durationSeconds", item.durationSeconds)
            )
        }
        prefs.edit().putString(KEY_HISTORY, arr.toString()).apply()
    }

    private fun createSecurePrefs(context: Context): SharedPreferences {
        return runCatching {
            val masterKey = MasterKey.Builder(context)
                .setKeyScheme(MasterKey.KeyScheme.AES256_GCM)
                .build()
            EncryptedSharedPreferences.create(
                context,
                SECURE_PREFS_NAME,
                masterKey,
                EncryptedSharedPreferences.PrefKeyEncryptionScheme.AES256_SIV,
                EncryptedSharedPreferences.PrefValueEncryptionScheme.AES256_GCM
            )
        }.getOrElse {
            context.getSharedPreferences(SECURE_PREFS_NAME, Context.MODE_PRIVATE)
        }
    }

    companion object {
        private const val PREFS_NAME = "agvoice_prefs"
        private const val SECURE_PREFS_NAME = "agvoice_secure_prefs"
        private const val KEY_API_KEY = "gemini_api_key"
        private const val KEY_MODE = "transcription_mode"
        private const val KEY_LIVE_MODEL = "gemini_live_model_id"
        private const val KEY_CLEANUP_MODEL = "gemini_cleanup_model_id"
        private const val KEY_VOCAB = "custom_vocabulary"
        private const val KEY_FLOATING_PILL = "floating_pill_enabled"
        private const val KEY_HAPTIC = "haptic_feedback"
        private const val KEY_AUTO_SPACE = "auto_space"
        private const val KEY_CLIPBOARD_FALLBACK = "clipboard_fallback"
        private const val KEY_AUTO_SEND = "auto_send_enabled"
        private const val KEY_VOICE_SEND_TRIGGER = "voice_send_trigger_enabled"
        private const val KEY_HISTORY = "dictation_history"
        private const val MAX_HISTORY_ITEMS = 60
    }
}
