package com.agvoice.android.ime

import android.content.Context
import android.content.Intent
import android.graphics.Color
import android.graphics.drawable.GradientDrawable
import android.inputmethodservice.InputMethodService
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.text.TextUtils
import android.util.TypedValue
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputMethodManager
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.TextView
import com.agvoice.android.AGVoiceApplication
import com.agvoice.android.MainActivity
import com.agvoice.android.R
import com.agvoice.android.dictation.DeliveryResult
import com.agvoice.android.dictation.DictationSource
import com.agvoice.android.dictation.DictationState
import com.agvoice.android.service.AGVoiceAccessibilityService
import com.agvoice.android.ui.WaveformBarsView
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlin.math.roundToInt

/**
 * Native AGVoice Voice Keyboard (IME).
 * Works in every Android app without Overlay or Accessibility permissions, committing Gemini Live
 * transcripts directly into the active text box via currentInputConnection.
 */
class AGVoiceInputMethodService : InputMethodService() {
    private val imeScope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val mainHandler = Handler(Looper.getMainLooper())

    private var stateCollectJob: Job? = null
    private var settingsCollectJob: Job? = null

    private lateinit var modeBadge: TextView
    private lateinit var autoSendBadge: TextView
    private lateinit var statusLabel: TextView
    private lateinit var transcriptPreview: TextView
    private lateinit var waveformView: WaveformBarsView
    private lateinit var micButtonBg: FrameLayout
    private lateinit var micIcon: ImageView
    private lateinit var spaceOrCancelBtn: TextView

    override fun onCreateInputView(): View {
        val density = resources.displayMetrics.density
        fun dp(v: Int): Int = (v * density).roundToInt()

        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(Color.parseColor("#0D1017"))
            setPadding(dp(14), dp(10), dp(14), dp(12))
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            )
        }

        // --- Top Bar: Mode badge | Status | Settings ---
        val topBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            )
        }

        modeBadge = TextView(this).apply {
            text = AGVoiceApplication.instance.settings.mode.shortBadge
            setTextColor(Color.parseColor("#E5EAF4"))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
            setPadding(dp(10), dp(5), dp(10), dp(5))
            background = pillDrawable("#1B2130", "#2E374B", dp(14).toFloat())
            setOnClickListener {
                val settings = AGVoiceApplication.instance.settings
                settings.mode = settings.mode.next()
            }
        }

        autoSendBadge = TextView(this).apply {
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 11.5f)
            setPadding(dp(9), dp(5), dp(9), dp(5))
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply {
                marginStart = dp(6)
            }
            setOnClickListener {
                val settings = AGVoiceApplication.instance.settings
                settings.autoSendEnabled = !settings.autoSendEnabled
            }
        }
        renderAutoSendBadge(AGVoiceApplication.instance.settings.autoSendEnabled)

        statusLabel = TextView(this).apply {
            text = "Gemini Live"
            setTextColor(Color.parseColor("#8D96AA"))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
            gravity = Gravity.CENTER
            isSingleLine = true
            ellipsize = TextUtils.TruncateAt.END
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginStart = dp(8)
                marginEnd = dp(8)
            }
        }

        val settingsBtn = ImageView(this).apply {
            setImageResource(R.drawable.ic_settings)
            setColorFilter(Color.parseColor("#9BA4B8"))
            setPadding(dp(6), dp(6), dp(6), dp(6))
            layoutParams = LinearLayout.LayoutParams(dp(32), dp(32))
            setOnClickListener {
                val intent = Intent(this@AGVoiceInputMethodService, MainActivity::class.java).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                startActivity(intent)
            }
        }

        topBar.addView(modeBadge)
        topBar.addView(autoSendBadge)
        topBar.addView(statusLabel)
        topBar.addView(settingsBtn)

        // --- Live Transcript Preview ---
        transcriptPreview = TextView(this).apply {
            text = "Tap or hold mic to dictate"
            setTextColor(Color.parseColor("#7E879A"))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13.5f)
            gravity = Gravity.CENTER
            maxLines = 2
            minLines = 2
            ellipsize = TextUtils.TruncateAt.START
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply {
                topMargin = dp(8)
                bottomMargin = dp(6)
            }
        }

        // --- Center Stage: Mic Button + Waveform ---
        val centerStage = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                dp(82)
            )
        }

        waveformView = WaveformBarsView(this).apply {
            visibility = View.INVISIBLE
            layoutParams = LinearLayout.LayoutParams(dp(64), dp(34)).apply {
                marginEnd = dp(16)
            }
        }

        micButtonBg = FrameLayout(this).apply {
            layoutParams = LinearLayout.LayoutParams(dp(68), dp(68))
            background = circleDrawable("#2563EB", "#6093FF")
            elevation = dp(6).toFloat()
        }

        micIcon = ImageView(this).apply {
            setImageResource(R.drawable.ic_mic)
            setColorFilter(Color.WHITE)
            layoutParams = FrameLayout.LayoutParams(dp(30), dp(30), Gravity.CENTER)
        }
        micButtonBg.addView(micIcon)
        attachMicTouchBehavior(micButtonBg)

        // Balancing spacer on right so mic stays centered
        val rightSpacer = View(this).apply {
            layoutParams = LinearLayout.LayoutParams(dp(64), dp(34)).apply {
                marginStart = dp(16)
            }
        }

        centerStage.addView(waveformView)
        centerStage.addView(micButtonBg)
        centerStage.addView(rightSpacer)

        // --- Bottom Action Bar: Keyboard Switch | Space/Cancel | Backspace | Send ---
        val bottomBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                dp(44)
            ).apply {
                topMargin = dp(8)
            }
        }

        val switchKbBtn = makeIconKey(R.drawable.ic_keyboard, dp(48), dp(42)) {
            switchBackToPreviousKeyboard()
        }

        spaceOrCancelBtn = TextView(this).apply {
            text = "Space"
            setTextColor(Color.parseColor("#D5DCEB"))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
            gravity = Gravity.CENTER
            background = pillDrawable("#181D29", "#283144", dp(12).toFloat())
            layoutParams = LinearLayout.LayoutParams(0, dp(42), 1f).apply {
                marginStart = dp(8)
                marginEnd = dp(8)
            }
            setOnClickListener {
                val controller = AGVoiceApplication.instance.dictationController
                if (controller.state.value.isBusy) {
                    controller.cancelDictation()
                } else {
                    currentInputConnection?.commitText(" ", 1)
                }
            }
        }

        val backspaceBtn = makeIconKey(R.drawable.ic_backspace, dp(48), dp(42)) {}
        attachRepeatableBackspace(backspaceBtn)

        val sendBtn = makeIconKey(
            iconRes = R.drawable.ic_send,
            widthPx = dp(52),
            heightPx = dp(42),
            fillHex = "#1E3A6E",
            strokeHex = "#3B82F6"
        ) {
            performEnterOrSendAction()
        }.apply {
            (layoutParams as LinearLayout.LayoutParams).marginStart = dp(8)
        }

        bottomBar.addView(switchKbBtn)
        bottomBar.addView(spaceOrCancelBtn)
        bottomBar.addView(backspaceBtn)
        bottomBar.addView(sendBtn)

        root.addView(topBar)
        root.addView(transcriptPreview)
        root.addView(centerStage)
        root.addView(bottomBar)

        observeStreams()
        return root
    }

    override fun onFinishInputView(finishingInput: Boolean) {
        val controller = AGVoiceApplication.instance.dictationController
        val s = controller.state.value
        if (s is DictationState.Recording && s.source == DictationSource.VOICE_KEYBOARD) {
            controller.stopAndFinish()
        }
        super.onFinishInputView(finishingInput)
    }

    override fun onDestroy() {
        stateCollectJob?.cancel()
        settingsCollectJob?.cancel()
        mainHandler.removeCallbacksAndMessages(null)
        imeScope.cancel()
        super.onDestroy()
    }

    private fun attachMicTouchBehavior(view: View) {
        val holdThresholdMs = 340L
        var startedByHold = false

        val holdRunnable = Runnable {
            val controller = AGVoiceApplication.instance.dictationController
            if (!controller.state.value.isBusy) {
                startedByHold = true
                startKeyboardDictation()
            }
        }

        view.setOnTouchListener { v, event ->
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    startedByHold = false
                    v.animate().scaleX(0.94f).scaleY(0.94f).setDuration(80).start()
                    mainHandler.postDelayed(holdRunnable, holdThresholdMs)
                    true
                }

                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    mainHandler.removeCallbacks(holdRunnable)
                    v.animate().scaleX(1f).scaleY(1f).setDuration(100).start()
                    if (startedByHold) {
                        AGVoiceApplication.instance.dictationController.stopAndFinish()
                    } else {
                        toggleKeyboardDictation()
                    }
                    true
                }

                else -> false
            }
        }
    }

    private fun toggleKeyboardDictation() {
        val controller = AGVoiceApplication.instance.dictationController
        when (controller.state.value) {
            is DictationState.Recording -> controller.stopAndFinish()
            is DictationState.Finalizing -> Unit
            else -> startKeyboardDictation()
        }
    }

    private fun startKeyboardDictation() {
        val controller = AGVoiceApplication.instance.dictationController
        controller.startDictation(
            source = DictationSource.VOICE_KEYBOARD,
            onDeliverText = { finalText, shouldAutoSend ->
                commitTranscriptToInputConnection(finalText, shouldAutoSend)
            }
        )
    }

    private fun commitTranscriptToInputConnection(text: String, shouldAutoSend: Boolean): DeliveryResult {
        val ic = currentInputConnection ?: return DeliveryResult.FAILED
        if (text.isNotEmpty()) {
            val autoSpace = AGVoiceApplication.instance.settings.autoSpaceEnabled
            val prefix = if (autoSpace) {
                val before = ic.getTextBeforeCursor(1, 0)?.toString().orEmpty()
                if (before.isNotEmpty() && !before[0].isWhitespace() && !text.startsWith(" ")) " " else ""
            } else {
                ""
            }
            val ok = ic.commitText(prefix + text, 1)
            if (!ok) return DeliveryResult.FAILED
        } else if (!shouldAutoSend) {
            return DeliveryResult.FAILED
        }

        if (shouldAutoSend) {
            mainHandler.postDelayed({
                triggerKeyboardAutoSend()
            }, 130L)
            return DeliveryResult.SENT
        }

        return DeliveryResult.INSERTED
    }

    private fun triggerKeyboardAutoSend() {
        val info = currentInputEditorInfo
        val imeOpts = info?.imeOptions ?: 0
        val actionId = imeOpts and EditorInfo.IME_MASK_ACTION
        val noEnterAction = (imeOpts and EditorInfo.IME_FLAG_NO_ENTER_ACTION) != 0
        val hasExplicitImeAction = !noEnterAction && (
            actionId == EditorInfo.IME_ACTION_SEND ||
                actionId == EditorInfo.IME_ACTION_SEARCH ||
                actionId == EditorInfo.IME_ACTION_GO ||
                actionId == EditorInfo.IME_ACTION_DONE
            )

        // In chat/AI apps (WhatsApp, ChatGPT, Claude, TickTick), the input often uses IME_ACTION_NONE
        // and relies on an on-screen Send/Save button. Prefer Accessibility Send click when connected.
        if (!hasExplicitImeAction && AGVoiceAccessibilityService.isConnected.value) {
            if (AGVoiceAccessibilityService.triggerAutoSend(delayMs = 0L)) {
                return
            }
        }

        performEnterOrSendAction()
    }

    private fun attachRepeatableBackspace(view: View) {
        var repeating = false
        val repeatRunnable = object : Runnable {
            override fun run() {
                if (!repeating) return
                currentInputConnection?.deleteSurroundingText(1, 0)
                mainHandler.postDelayed(this, 65L)
            }
        }

        view.setOnTouchListener { v, event ->
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    v.alpha = 0.7f
                    currentInputConnection?.deleteSurroundingText(1, 0)
                    repeating = true
                    mainHandler.postDelayed(repeatRunnable, 380L)
                    true
                }

                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    v.alpha = 1f
                    repeating = false
                    mainHandler.removeCallbacks(repeatRunnable)
                    true
                }

                else -> false
            }
        }
    }

    private fun performEnterOrSendAction() {
        val ic = currentInputConnection ?: return
        val info = currentInputEditorInfo
        val actionId = info?.imeOptions?.and(EditorInfo.IME_MASK_ACTION) ?: EditorInfo.IME_ACTION_NONE
        val isMultiLine = (info?.inputType ?: 0) and android.text.InputType.TYPE_TEXT_FLAG_MULTI_LINE != 0

        if (actionId == EditorInfo.IME_ACTION_SEND ||
            actionId == EditorInfo.IME_ACTION_SEARCH ||
            actionId == EditorInfo.IME_ACTION_GO ||
            actionId == EditorInfo.IME_ACTION_DONE
        ) {
            if (!ic.performEditorAction(actionId)) {
                sendDefaultEditorAction(true)
            }
        } else if (isMultiLine) {
            ic.commitText("\n", 1)
        } else {
            sendDefaultEditorAction(true)
        }
    }

    private fun switchBackToPreviousKeyboard() {
        val switched = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            runCatching { switchToPreviousInputMethod() }.getOrDefault(false)
        } else {
            false
        }
        if (!switched) {
            val imm = getSystemService(Context.INPUT_METHOD_SERVICE) as? InputMethodManager
            imm?.showInputMethodPicker()
        }
    }

    private fun observeStreams() {
        stateCollectJob?.cancel()
        settingsCollectJob?.cancel()

        val app = AGVoiceApplication.instance
        settingsCollectJob = imeScope.launch {
            app.settings.snapshot.collect { snap ->
                modeBadge.text = snap.mode.shortBadge
                renderAutoSendBadge(snap.autoSendEnabled)
            }
        }

        stateCollectJob = imeScope.launch {
            app.dictationController.state.collect { state ->
                renderState(state)
            }
        }
    }

    private fun renderState(state: DictationState) {
        val density = resources.displayMetrics.density
        fun dp(v: Int): Int = (v * density).roundToInt()

        when (state) {
            is DictationState.Idle -> {
                statusLabel.text = "Gemini Live"
                statusLabel.setTextColor(Color.parseColor("#8D96AA"))
                transcriptPreview.text = "Tap or hold mic to dictate"
                transcriptPreview.setTextColor(Color.parseColor("#7E879A"))
                waveformView.visibility = View.INVISIBLE
                micButtonBg.background = circleDrawable("#2563EB", "#6093FF")
                micIcon.setImageResource(R.drawable.ic_mic)
                spaceOrCancelBtn.text = "Space"
                spaceOrCancelBtn.setTextColor(Color.parseColor("#D5DCEB"))
                spaceOrCancelBtn.background = pillDrawable("#181D29", "#283144", dp(12).toFloat())
            }

            is DictationState.Recording -> {
                val secs = state.durationSeconds.toInt().coerceAtLeast(0)
                statusLabel.text = "Listening  %d:%02d".format(secs / 60, secs % 60)
                statusLabel.setTextColor(Color.parseColor("#FF8589"))
                transcriptPreview.text = state.livePreview.ifBlank { "Speak now..." }
                transcriptPreview.setTextColor(Color.parseColor("#F4F7FC"))
                waveformView.visibility = View.VISIBLE
                waveformView.setBarColor(Color.parseColor("#FF5A5F"))
                waveformView.setLevel(state.audioLevel, isRecording = true)
                micButtonBg.background = circleDrawable("#EF4444", "#FF8B8F")
                micIcon.setImageResource(R.drawable.ic_stop)
                spaceOrCancelBtn.text = "Cancel"
                spaceOrCancelBtn.setTextColor(Color.parseColor("#FCA5A5"))
                spaceOrCancelBtn.background = pillDrawable("#2A1418", "#7F1D1D", dp(12).toFloat())
            }

            is DictationState.Finalizing -> {
                statusLabel.text = "Finishing..."
                statusLabel.setTextColor(Color.parseColor("#93C5FD"))
                transcriptPreview.text = state.livePreview.ifBlank { "Polishing transcript..." }
                transcriptPreview.setTextColor(Color.parseColor("#DBEAFE"))
                waveformView.visibility = View.VISIBLE
                waveformView.setBarColor(Color.parseColor("#4F8CFF"))
                waveformView.setLevel(0.35f, isRecording = true)
                micButtonBg.background = circleDrawable("#1D4ED8", "#60A5FA")
                micIcon.setImageResource(R.drawable.ic_mic)
                spaceOrCancelBtn.text = "Cancel"
            }

            is DictationState.ResultBanner -> {
                statusLabel.text = when {
                    state.autoSent -> "Sent"
                    state.copiedOnly -> "Copied"
                    else -> "Inserted"
                }
                statusLabel.setTextColor(Color.parseColor("#86EFAC"))
                transcriptPreview.text = state.text
                transcriptPreview.setTextColor(Color.parseColor("#DCFCE7"))
                waveformView.visibility = View.INVISIBLE
                micButtonBg.background = circleDrawable("#2563EB", "#6093FF")
                micIcon.setImageResource(R.drawable.ic_mic)
                spaceOrCancelBtn.text = "Space"
                spaceOrCancelBtn.setTextColor(Color.parseColor("#D5DCEB"))
                spaceOrCancelBtn.background = pillDrawable("#181D29", "#283144", dp(12).toFloat())
            }

            is DictationState.ErrorBanner -> {
                statusLabel.text = "Error"
                statusLabel.setTextColor(Color.parseColor("#FCA5A5"))
                transcriptPreview.text = state.message
                transcriptPreview.setTextColor(Color.parseColor("#FECACA"))
                waveformView.visibility = View.INVISIBLE
                micButtonBg.background = circleDrawable("#2563EB", "#6093FF")
                micIcon.setImageResource(R.drawable.ic_mic)
                spaceOrCancelBtn.text = "Space"
                spaceOrCancelBtn.setTextColor(Color.parseColor("#D5DCEB"))
                spaceOrCancelBtn.background = pillDrawable("#181D29", "#283144", dp(12).toFloat())
            }
        }
    }

    private fun makeIconKey(
        iconRes: Int,
        widthPx: Int,
        heightPx: Int,
        fillHex: String = "#181D29",
        strokeHex: String = "#283144",
        onClick: () -> Unit
    ): FrameLayout {
        val density = resources.displayMetrics.density
        val container = FrameLayout(this).apply {
            layoutParams = LinearLayout.LayoutParams(widthPx, heightPx)
            background = pillDrawable(fillHex, strokeHex, 12f * density)
            setOnClickListener { onClick() }
        }
        val iconSize = (20 * density).roundToInt()
        val iv = ImageView(this).apply {
            setImageResource(iconRes)
            setColorFilter(Color.parseColor("#E2E8F0"))
            layoutParams = FrameLayout.LayoutParams(iconSize, iconSize, Gravity.CENTER)
        }
        container.addView(iv)
        return container
    }

    private fun renderAutoSendBadge(enabled: Boolean) {
        val density = resources.displayMetrics.density
        if (enabled) {
            autoSendBadge.text = "Send: ON"
            autoSendBadge.setTextColor(Color.parseColor("#86EFAC"))
            autoSendBadge.background = pillDrawable("#11281D", "#22C55E", 14f * density)
        } else {
            autoSendBadge.text = "Send: OFF"
            autoSendBadge.setTextColor(Color.parseColor("#8D96AA"))
            autoSendBadge.background = pillDrawable("#161B26", "#283144", 14f * density)
        }
    }

    private fun pillDrawable(fillHex: String, strokeHex: String, radiusPx: Float): GradientDrawable =
        GradientDrawable().apply {
            shape = GradientDrawable.RECTANGLE
            cornerRadius = radiusPx
            setColor(Color.parseColor(fillHex))
            setStroke((1 * resources.displayMetrics.density).roundToInt().coerceAtLeast(1), Color.parseColor(strokeHex))
        }

    private fun circleDrawable(fillHex: String, strokeHex: String): GradientDrawable =
        GradientDrawable().apply {
            shape = GradientDrawable.OVAL
            setColor(Color.parseColor(fillHex))
            setStroke((2 * resources.displayMetrics.density).roundToInt().coerceAtLeast(2), Color.parseColor(strokeHex))
        }
}
