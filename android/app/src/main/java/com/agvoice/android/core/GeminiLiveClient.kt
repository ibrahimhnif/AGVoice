package com.agvoice.android.core

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString
import org.json.JSONArray
import org.json.JSONObject
import java.util.concurrent.TimeUnit

class GeminiLiveException(message: String, cause: Throwable? = null) : Exception(message, cause)

/**
 * Real-time Gemini Live API WebSocket client for Android.
 * Streams 16 kHz mono Int16 PCM chunks in strict FIFO order:
 * setup -> wait setupComplete -> activityStart -> PCM chunks -> 160ms trailing silence -> activityEnd -> turnComplete.
 */
class GeminiLiveClient(
    private val httpClient: OkHttpClient = OkHttpClient.Builder()
        .connectTimeout(15, TimeUnit.SECONDS)
        .readTimeout(0, TimeUnit.SECONDS)
        .writeTimeout(15, TimeUnit.SECONDS)
        .pingInterval(20, TimeUnit.SECONDS)
        .build()
) {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val sessionLock = Any()

    private class ActiveSession(
        val isSmartMode: Boolean,
        val onTranscriptUpdate: (String) -> Unit
    ) {
        val audioChannel = Channel<ByteArray>(Channel.UNLIMITED)
        val openDeferred = CompletableDeferred<Unit>()
        val setupDeferred = CompletableDeferred<Unit>()
        val turnDoneDeferred = CompletableDeferred<Unit>()

        @Volatile
        var webSocket: WebSocket? = null

        @Volatile
        var sendJob: Job? = null

        @Volatile
        var cancelled: Boolean = false

        val stateLock = Any()
        var committedTranscript: String = ""
        var currentInterim: String = ""
        var receivedFinalThisTurn: Boolean = false
        var receivedTurnComplete: Boolean = false
        var sessionError: Throwable? = null
    }

    @Volatile
    private var activeSession: ActiveSession? = null

    suspend fun discoverModels(apiKey: String): GeminiDiscoveredModels = withContext(Dispatchers.IO) {
        val trimmedKey = apiKey.trim()
        if (trimmedKey.isEmpty()) {
            throw GeminiLiveException("Gemini API key belum diisi. Tambahkan di tab Setup.")
        }

        val url = "https://generativelanguage.googleapis.com/v1beta/models"
            .toHttpUrl()
            .newBuilder()
            .addQueryParameter("key", trimmedKey)
            .addQueryParameter("pageSize", "200")
            .build()

        val request = Request.Builder().url(url).get().build()
        httpClient.newCall(request).execute().use { response ->
            val body = response.body?.string().orEmpty()
            if (!response.isSuccessful) {
                val msg = extractApiErrorMessage(body) ?: body.ifBlank { "HTTP ${response.code}" }
                throw GeminiLiveException("Gemini API HTTP ${response.code}: $msg")
            }
            GeminiLiveProtocol.parseDiscoveredModels(body)
        }
    }

    /**
     * Begins a live WebSocket transcription session and returns a thread-safe PCM chunk consumer.
     */
    fun beginStreamingSession(
        apiKey: String,
        modelId: String,
        mode: TranscriptionMode,
        customVocabulary: String,
        onTranscriptUpdate: (String) -> Unit
    ): (ByteArray) -> Unit {
        cancelSession()

        val trimmedKey = apiKey.trim()
        if (trimmedKey.isEmpty()) {
            throw GeminiLiveException("Gemini API key belum diisi. Tambahkan di tab Setup.")
        }

        val resolvedModel = modelId.trim().ifEmpty { GeminiLiveProtocol.DEFAULT_LIVE_MODEL_ID }
        val isTranscribe = GeminiLiveProtocol.isTranscribeLiveModel(resolvedModel)
        val isSmartMode = isTranscribe && (mode != TranscriptionMode.VERBATIM)

        val session = ActiveSession(
            isSmartMode = isSmartMode,
            onTranscriptUpdate = onTranscriptUpdate
        )

        synchronized(sessionLock) {
            activeSession = session
        }

        val wsUrl = "https://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
            .toHttpUrl()
            .newBuilder()
            .addQueryParameter("key", trimmedKey)
            .build()

        val request = Request.Builder().url(wsUrl).build()

        val listener = object : WebSocketListener() {
            override fun onOpen(webSocket: WebSocket, response: Response) {
                session.openDeferred.complete(Unit)
            }

            override fun onMessage(webSocket: WebSocket, text: String) {
                handleIncomingMessage(session, text)
            }

            override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
                handleIncomingMessage(session, bytes.utf8())
            }

            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                webSocket.close(1000, null)
                if (!session.cancelled && code != 1000) {
                    val msg = reason.ifBlank { "WebSocket closed ($code)" }
                    handleReceiveFailure(session, GeminiLiveException("Gemini Live closed: $msg"))
                } else {
                    completeTurnWait(session)
                }
            }

            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                if (session.cancelled) return
                val detail = response?.body?.string()?.let { extractApiErrorMessage(it) }
                    ?: response?.message?.takeIf { it.isNotBlank() }
                    ?: t.message
                    ?: "Connection failed"
                handleReceiveFailure(session, GeminiLiveException("Gemini Live connection failed: $detail", t))
            }
        }

        val ws = httpClient.newWebSocket(request, listener)
        session.webSocket = ws

        val setupJson = GeminiLiveProtocol.encodeSetupMessage(
            modelId = resolvedModel,
            mode = mode,
            customVocabulary = customVocabulary,
            useManualVAD = true
        )

        session.sendJob = scope.launch {
            try {
                withTimeout(10_000L) {
                    session.openDeferred.await()
                }

                if (!ws.send(setupJson)) {
                    throw GeminiLiveException("Failed to send Gemini Live setup payload.")
                }

                withTimeout(10_000L) {
                    session.setupDeferred.await()
                }

                ws.send(GeminiLiveProtocol.encodeActivityStart())

                for (chunk in session.audioChannel) {
                    if (session.cancelled) break
                    if (chunk.isEmpty()) continue
                    ws.send(GeminiLiveProtocol.encodeAudioChunk(chunk))
                }

                if (!session.cancelled) {
                    // Pad 160ms of trailing silence (16kHz * 2 bytes * 0.16s = 5120 bytes)
                    // so the acoustic model's lookahead window never clips the final syllable.
                    val trailingSilence = ByteArray(5120)
                    ws.send(GeminiLiveProtocol.encodeAudioChunk(trailingSilence))
                    ws.send(GeminiLiveProtocol.encodeActivityEnd())
                }
            } catch (_: TimeoutCancellationException) {
                recordSessionError(session, GeminiLiveException("Gemini Live setup timed out."))
            } catch (t: Throwable) {
                if (!session.cancelled) {
                    recordSessionError(
                        session,
                        if (t is GeminiLiveException) t else GeminiLiveException(t.message ?: "Streaming error", t)
                    )
                }
            }
        }

        return { pcmChunk ->
            if (!session.cancelled) {
                session.audioChannel.trySend(pcmChunk)
            }
        }
    }

    suspend fun finishSession(
        mode: TranscriptionMode,
        cleanupModelId: String,
        customVocabulary: String,
        apiKey: String
    ): String {
        val session = synchronized(sessionLock) { activeSession } ?: return ""

        // 1. Close audio channel so sendJob flushes remaining PCM + 160ms silence + activityEnd
        session.audioChannel.close()
        session.sendJob?.join()

        // 2. Wait for finalized inputTranscription + turnComplete / generationComplete
        val hasError = synchronized(session.stateLock) { session.sessionError != null }
        if (!hasError && !session.cancelled) {
            withTimeoutOrNull(8_000L) {
                session.turnDoneDeferred.await()
            }
        }

        val (rawMerged, capturedErr, usedNativeSmart) = synchronized(session.stateLock) {
            val committed = session.committedTranscript.trim()
            val interim = session.currentInterim.trim()
            val merged = committed.ifEmpty { interim }
            Triple(merged, session.sessionError, session.isSmartMode)
        }

        val rawText = DisfluencyScrubber.clean(rawMerged, mode)
        cancelSession()

        if (rawText.isEmpty()) {
            if (capturedErr != null) {
                throw capturedErr
            }
            return ""
        }

        val needsRestPolish = when (mode) {
            TranscriptionMode.VERBATIM -> false
            TranscriptionMode.SMART_CLEANUP -> !usedNativeSmart
            TranscriptionMode.FORMAL -> true
        }

        if (!needsRestPolish) {
            return rawText
        }

        val polished = runCatching {
            cleanupTextViaRest(
                rawTranscript = rawText,
                mode = mode,
                modelId = cleanupModelId,
                customVocabulary = customVocabulary,
                apiKey = apiKey
            )
        }.getOrNull()

        return polished?.takeIf { it.isNotBlank() } ?: rawText
    }

    fun cancelSession() {
        val session = synchronized(sessionLock) {
            val s = activeSession
            activeSession = null
            s
        } ?: return

        session.cancelled = true
        session.audioChannel.close()
        session.sendJob?.cancel()
        session.openDeferred.cancel()
        session.setupDeferred.cancel()
        session.turnDoneDeferred.complete(Unit)
        try {
            session.webSocket?.close(1000, "Session ended")
        } catch (_: Exception) {
            session.webSocket?.cancel()
        }
        session.webSocket = null
    }

    private fun handleIncomingMessage(session: ActiveSession, text: String) {
        if (session.cancelled) return
        val event = GeminiLiveProtocol.parseServerMessage(text) ?: return
        when (event) {
            is GeminiLiveEvent.SetupComplete -> {
                session.setupDeferred.complete(Unit)
            }

            is GeminiLiveEvent.InterimInputTranscription -> {
                val display = synchronized(session.stateLock) {
                    session.currentInterim = event.text
                    buildCombinedPreviewLocked(session)
                }
                if (display.isNotEmpty()) {
                    session.onTranscriptUpdate(display)
                }
            }

            is GeminiLiveEvent.FinalInputTranscription -> {
                val display = synchronized(session.stateLock) {
                    session.receivedFinalThisTurn = true
                    if (session.isSmartMode) {
                        session.committedTranscript = event.text
                    } else {
                        val trimmed = event.text.trim()
                        if (trimmed.isNotEmpty()) {
                            session.committedTranscript = when {
                                session.committedTranscript.isEmpty() -> trimmed
                                session.committedTranscript.endsWith(" ") || event.text.startsWith(" ") ->
                                    session.committedTranscript + event.text
                                else -> session.committedTranscript + " " + trimmed
                            }
                        }
                    }
                    session.currentInterim = ""
                    buildCombinedPreviewLocked(session)
                }
                if (display.isNotEmpty()) {
                    session.onTranscriptUpdate(display)
                }
            }

            is GeminiLiveEvent.TurnComplete -> {
                completeTurnWait(session)
            }

            is GeminiLiveEvent.Error -> {
                recordSessionError(session, GeminiLiveException("Gemini Live error: ${event.message}"))
            }

            is GeminiLiveEvent.Ignored -> Unit
        }
    }

    private fun buildCombinedPreviewLocked(session: ActiveSession): String {
        val base = session.committedTranscript.trim()
        val interim = session.currentInterim.trim()
        return when {
            base.isEmpty() -> interim
            interim.isEmpty() -> base
            else -> "$base $interim"
        }
    }

    private fun handleReceiveFailure(session: ActiveSession, error: Throwable) {
        val alreadyGotResult = synchronized(session.stateLock) {
            session.receivedFinalThisTurn || session.receivedTurnComplete
        }
        if (alreadyGotResult) {
            completeTurnWait(session)
            return
        }
        recordSessionError(session, error)
    }

    private fun recordSessionError(session: ActiveSession, error: Throwable) {
        synchronized(session.stateLock) {
            if (session.sessionError == null) {
                session.sessionError = error
            }
        }
        if (!session.openDeferred.isCompleted) {
            session.openDeferred.completeExceptionally(error)
        }
        if (!session.setupDeferred.isCompleted) {
            session.setupDeferred.completeExceptionally(error)
        }
        completeTurnWait(session)
    }

    private fun completeTurnWait(session: ActiveSession) {
        synchronized(session.stateLock) {
            session.receivedTurnComplete = true
        }
        session.turnDoneDeferred.complete(Unit)
    }

    private suspend fun cleanupTextViaRest(
        rawTranscript: String,
        mode: TranscriptionMode,
        modelId: String,
        customVocabulary: String,
        apiKey: String
    ): String = withContext(Dispatchers.IO) {
        val trimmedKey = apiKey.trim()
        if (trimmedKey.isEmpty()) return@withContext rawTranscript

        val cleanModel = GeminiLiveProtocol.stripModelsPrefix(
            modelId.trim().ifEmpty { GeminiLiveProtocol.DEFAULT_CLEANUP_MODEL_ID }
        )

        val url = "https://generativelanguage.googleapis.com/v1beta/models/$cleanModel:generateContent"
            .toHttpUrl()
            .newBuilder()
            .addQueryParameter("key", trimmedKey)
            .build()

        val prompt = GeminiLiveProtocol.buildTextCleanupPrompt(
            rawTranscript = rawTranscript,
            mode = mode,
            customVocabulary = customVocabulary
        )

        val bodyJson = JSONObject()
            .put(
                "contents",
                JSONArray().put(
                    JSONObject()
                        .put("role", "user")
                        .put("parts", JSONArray().put(JSONObject().put("text", prompt)))
                )
            )
            .put("generationConfig", JSONObject().put("temperature", 0.1))
            .toString()

        val request = Request.Builder()
            .url(url)
            .post(bodyJson.toRequestBody("application/json; charset=utf-8".toMediaType()))
            .build()

        val restClient = httpClient.newBuilder()
            .readTimeout(12, TimeUnit.SECONDS)
            .build()

        restClient.newCall(request).execute().use { response ->
            if (!response.isSuccessful) return@withContext rawTranscript
            val respBody = response.body?.string().orEmpty()
            val obj = try {
                JSONObject(respBody)
            } catch (_: Exception) {
                return@withContext rawTranscript
            }
            val parts = obj.optJSONArray("candidates")
                ?.optJSONObject(0)
                ?.optJSONObject("content")
                ?.optJSONArray("parts")
                ?: return@withContext rawTranscript

            val sb = StringBuilder()
            for (i in 0 until parts.length()) {
                val text = parts.optJSONObject(i)?.optString("text", "").orEmpty()
                sb.append(text)
            }
            sb.toString().trim().ifEmpty { rawTranscript }
        }
    }

    private fun extractApiErrorMessage(body: String): String? {
        return try {
            val err = JSONObject(body).optJSONObject("error")
            err?.optString("message")?.takeIf { it.isNotBlank() }
        } catch (_: Exception) {
            null
        }
    }
}
