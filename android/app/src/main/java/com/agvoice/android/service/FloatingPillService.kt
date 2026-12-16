package com.agvoice.android.service

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.provider.Settings
import android.text.TextUtils
import android.util.TypedValue
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.WindowManager
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.TextView
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import com.agvoice.android.AGVoiceApplication
import com.agvoice.android.MainActivity
import com.agvoice.android.R
import com.agvoice.android.dictation.DeliveryResult
import com.agvoice.android.dictation.DictationSource
import com.agvoice.android.dictation.DictationState
import com.agvoice.android.ui.WaveformBarsView
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlin.math.abs
import kotlin.math.roundToInt

/**
 * Persistent foreground service hosting the Wispr-Flow-style draggable Floating Pill HUD.
 * Uses SPECIAL_USE foreground type while idle and upgrades to MICROPHONE type only while actively recording.
 */
class FloatingPillService : Service() {
    private val serviceScope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val mainHandler = Handler(Looper.getMainLooper())

    private lateinit var windowManager: WindowManager
    private var rootView: LinearLayout? = null
    private var layoutParams: WindowManager.LayoutParams? = null

    private lateinit var pillContainer: LinearLayout
    private lateinit var topRow: LinearLayout
    private lateinit var micIcon: ImageView
    private lateinit var labelText: TextView
    private lateinit var waveformView: WaveformBarsView
    private lateinit var cancelBtn: ImageView
    private lateinit var previewText: TextView

    private var stateCollectJob: Job? = null
    private var settingsCollectJob: Job? = null
    private var currentFgsIsMic = false
    private var autoSendEnabled = false

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        windowManager = getSystemService(Context.WINDOW_SERVICE) as WindowManager
        createNotificationChannel()
        startForegroundCompat(isMicrophone = false)

        if (!Settings.canDrawOverlays(this)) {
            stopSelf()
            return
        }

        buildOverlayView()
        attachOverlay()
        observeDictationState()
        _isRunning.value = true
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            AGVoiceApplication.instance.settings.floatingPillEnabled = false
            stopSelf()
            return START_NOT_STICKY
        }
        return START_STICKY
    }

    override fun onDestroy() {
        _isRunning.value = false
        stateCollectJob?.cancel()
        settingsCollectJob?.cancel()
        mainHandler.removeCallbacksAndMessages(null)
        serviceScope.cancel()
        detachOverlay()
        super.onDestroy()
    }

    private fun buildOverlayView() {
        val density = resources.displayMetrics.density
        fun dp(v: Int): Int = (v * density).roundToInt()

        pillContainer = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(12), dp(8), dp(12), dp(8))
            elevation = dp(10).toFloat()
            background = createPillBackground(
                fillColor = Color.parseColor("#EC131722"),
                strokeColor = Color.parseColor("#38FFFFFF"),
                radiusPx = dp(24).toFloat()
            )
        }

        topRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }

        micIcon = ImageView(this).apply {
            setImageResource(R.drawable.ic_mic)
            setColorFilter(Color.parseColor("#FF5A5F"))
            layoutParams = LinearLayout.LayoutParams(dp(18), dp(18)).apply {
                marginEnd = dp(6)
            }
        }

        waveformView = WaveformBarsView(this).apply {
            visibility = View.GONE
            layoutParams = LinearLayout.LayoutParams(dp(44), dp(18)).apply {
                marginEnd = dp(8)
            }
        }

        labelText = TextView(this).apply {
            text = "AG"
            setTextColor(Color.parseColor("#F4F6FA"))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.5f)
            isSingleLine = true
            ellipsize = TextUtils.TruncateAt.END
            maxWidth = dp(180)
        }

        cancelBtn = ImageView(this).apply {
            setImageResource(R.drawable.ic_close)
            setColorFilter(Color.parseColor("#B0B7C6"))
            visibility = View.GONE
            setPadding(dp(4), dp(4), dp(4), dp(4))
            layoutParams = LinearLayout.LayoutParams(dp(24), dp(24)).apply {
                marginStart = dp(8)
            }
            setOnClickListener {
                AGVoiceApplication.instance.dictationController.cancelDictation()
            }
        }

        topRow.addView(micIcon)
        topRow.addView(waveformView)
        topRow.addView(labelText)
        topRow.addView(cancelBtn)

        previewText = TextView(this).apply {
            visibility = View.GONE
            setTextColor(Color.parseColor("#DCE2EE"))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.5f)
            maxLines = 2
            ellipsize = TextUtils.TruncateAt.START
            maxWidth = dp(248)
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply {
                topMargin = dp(4)
            }
        }

        pillContainer.addView(topRow)
        pillContainer.addView(previewText)

        attachPillTouchBehavior(pillContainer)
        rootView = pillContainer
    }

    private fun attachPillTouchBehavior(view: View) {
        val density = resources.displayMetrics.density
        val touchSlopPx = (10 * density)
        val holdThresholdMs = 340L

        var initialX = 0
        var initialY = 0
        var initialTouchX = 0f
        var initialTouchY = 0f
        var isDragging = false
        var startedByHold = false

        val holdRunnable = Runnable {
            if (!isDragging) {
                val controller = AGVoiceApplication.instance.dictationController
                if (!controller.state.value.isBusy) {
                    startedByHold = true
                    startOverlayDictation()
                }
            }
        }

        view.setOnTouchListener { _, event ->
            val params = layoutParams ?: return@setOnTouchListener false
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    initialX = params.x
                    initialY = params.y
                    initialTouchX = event.rawX
                    initialTouchY = event.rawY
                    isDragging = false
                    startedByHold = false
                    mainHandler.postDelayed(holdRunnable, holdThresholdMs)
                    true
                }

                MotionEvent.ACTION_MOVE -> {
                    val dx = event.rawX - initialTouchX
                    val dy = event.rawY - initialTouchY
                    if (!isDragging && (abs(dx) > touchSlopPx || abs(dy) > touchSlopPx)) {
                        isDragging = true
                        mainHandler.removeCallbacks(holdRunnable)
                    }
                    if (isDragging) {
                        params.x = (initialX + dx).roundToInt()
                        params.y = (initialY + dy).roundToInt()
                        safeUpdateViewLayout()
                    }
                    true
                }

                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    mainHandler.removeCallbacks(holdRunnable)
                    if (isDragging) {
                        snapToHorizontalEdge()
                    } else if (startedByHold) {
                        // Push-to-Talk release -> stop & transcribe
                        AGVoiceApplication.instance.dictationController.stopAndFinish()
                    } else {
                        // Short tap -> Toggle dictation
                        toggleOverlayDictation()
                    }
                    true
                }

                else -> false
            }
        }
    }

    private fun toggleOverlayDictation() {
        val controller = AGVoiceApplication.instance.dictationController
        when (controller.state.value) {
            is DictationState.Recording -> controller.stopAndFinish()
            is DictationState.Finalizing -> Unit
            else -> startOverlayDictation()
        }
    }

    private fun startOverlayDictation() {
        val controller = AGVoiceApplication.instance.dictationController
        if (controller.hasMicPermission()) {
            startForegroundCompat(isMicrophone = true)
        }
        val started = controller.startDictation(
            source = DictationSource.FLOATING_PILL,
            onDeliverText = { finalText, shouldAutoSend ->
                val result = AGVoiceAccessibilityService.injectText(finalText, autoSend = shouldAutoSend)
                if (result == DeliveryResult.INSERTED || result == DeliveryResult.SENT) {
                    result
                } else {
                    DeliveryResult.FAILED
                }
            }
        )
        if (!started) {
            startForegroundCompat(isMicrophone = false)
        }
    }

    private fun observeDictationState() {
        val app = AGVoiceApplication.instance
        settingsCollectJob = serviceScope.launch {
            app.settings.snapshot.collect { snap ->
                autoSendEnabled = snap.autoSendEnabled
                if (app.dictationController.state.value is DictationState.Idle) {
                    renderState(DictationState.Idle)
                }
            }
        }
        stateCollectJob = serviceScope.launch {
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
                if (currentFgsIsMic) startForegroundCompat(isMicrophone = false)
                pillContainer.background = createPillBackground(
                    fillColor = Color.parseColor("#E6131722"),
                    strokeColor = Color.parseColor(if (autoSendEnabled) "#8822C55E" else "#38FFFFFF"),
                    radiusPx = dp(22).toFloat()
                )
                micIcon.visibility = View.VISIBLE
                micIcon.setImageResource(R.drawable.ic_mic)
                micIcon.setColorFilter(Color.parseColor("#FF5A5F"))
                waveformView.visibility = View.GONE
                cancelBtn.visibility = View.GONE
                previewText.visibility = View.GONE
                labelText.text = if (autoSendEnabled) "AG · Send" else "AG"
                labelText.setTextColor(Color.parseColor(if (autoSendEnabled) "#86EFAC" else "#F4F6FA"))
            }

            is DictationState.Recording -> {
                pillContainer.background = createPillBackground(
                    fillColor = Color.parseColor("#F5151924"),
                    strokeColor = Color.parseColor("#CCFF5A5F"),
                    radiusPx = dp(20).toFloat()
                )
                micIcon.visibility = View.VISIBLE
                micIcon.setImageResource(R.drawable.ic_stop)
                micIcon.setColorFilter(Color.parseColor("#FF5A5F"))
                waveformView.visibility = View.VISIBLE
                waveformView.setBarColor(Color.parseColor("#FF5A5F"))
                waveformView.setLevel(state.audioLevel, isRecording = true)
                cancelBtn.visibility = View.VISIBLE
                labelText.text = formatDuration(state.durationSeconds)
                labelText.setTextColor(Color.parseColor("#FFFFFF"))

                if (state.livePreview.isNotBlank()) {
                    previewText.visibility = View.VISIBLE
                    previewText.text = state.livePreview
                } else {
                    previewText.visibility = View.GONE
                }
            }

            is DictationState.Finalizing -> {
                if (currentFgsIsMic) startForegroundCompat(isMicrophone = false)
                pillContainer.background = createPillBackground(
                    fillColor = Color.parseColor("#F5151924"),
                    strokeColor = Color.parseColor("#CC4F8CFF"),
                    radiusPx = dp(20).toFloat()
                )
                micIcon.visibility = View.GONE
                waveformView.visibility = View.VISIBLE
                waveformView.setBarColor(Color.parseColor("#4F8CFF"))
                waveformView.setLevel(0.35f, isRecording = true)
                cancelBtn.visibility = View.GONE
                labelText.text = "Finishing..."
                labelText.setTextColor(Color.parseColor("#BFD6FF"))
                if (state.livePreview.isNotBlank()) {
                    previewText.visibility = View.VISIBLE
                    previewText.text = state.livePreview
                } else {
                    previewText.visibility = View.GONE
                }
            }

            is DictationState.ResultBanner -> {
                if (currentFgsIsMic) startForegroundCompat(isMicrophone = false)
                pillContainer.background = createPillBackground(
                    fillColor = Color.parseColor("#F511221B"),
                    strokeColor = Color.parseColor("#CC22C55E"),
                    radiusPx = dp(20).toFloat()
                )
                micIcon.visibility = View.GONE
                waveformView.visibility = View.GONE
                cancelBtn.visibility = View.GONE
                labelText.text = when {
                    state.autoSent -> "Sent"
                    state.copiedOnly -> "Copied to clipboard"
                    else -> "Inserted"
                }
                labelText.setTextColor(Color.parseColor("#86EFAC"))
                previewText.visibility = View.VISIBLE
                previewText.text = state.text
            }

            is DictationState.ErrorBanner -> {
                if (currentFgsIsMic) startForegroundCompat(isMicrophone = false)
                pillContainer.background = createPillBackground(
                    fillColor = Color.parseColor("#F5281316"),
                    strokeColor = Color.parseColor("#CCEF4444"),
                    radiusPx = dp(20).toFloat()
                )
                micIcon.visibility = View.GONE
                waveformView.visibility = View.GONE
                cancelBtn.visibility = View.GONE
                labelText.text = "AGVoice"
                labelText.setTextColor(Color.parseColor("#FCA5A5"))
                previewText.visibility = View.VISIBLE
                previewText.text = state.message
            }
        }
        safeUpdateViewLayout()
    }

    private fun attachOverlay() {
        val view = rootView ?: return
        val dm = resources.displayMetrics
        val marginPx = (12 * dm.density).roundToInt()

        val params = WindowManager.LayoutParams(
            WindowManager.LayoutParams.WRAP_CONTENT,
            WindowManager.LayoutParams.WRAP_CONTENT,
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
            PixelFormat.TRANSLUCENT
        ).apply {
            gravity = Gravity.TOP or Gravity.START
            x = dm.widthPixels - (110 * dm.density).roundToInt() - marginPx
            y = (dm.heightPixels * 0.42f).roundToInt()
        }

        layoutParams = params
        try {
            windowManager.addView(view, params)
        } catch (_: Exception) {
            stopSelf()
        }
    }

    private fun detachOverlay() {
        val view = rootView ?: return
        rootView = null
        try {
            windowManager.removeView(view)
        } catch (_: Exception) {
        }
    }

    private fun safeUpdateViewLayout() {
        val view = rootView ?: return
        val params = layoutParams ?: return
        try {
            windowManager.updateViewLayout(view, params)
        } catch (_: Exception) {
        }
    }

    private fun snapToHorizontalEdge() {
        val view = rootView ?: return
        val params = layoutParams ?: return
        val dm = resources.displayMetrics
        val marginPx = (10 * dm.density).roundToInt()
        val centerX = params.x + view.width / 2
        params.x = if (centerX < dm.widthPixels / 2) {
            marginPx
        } else {
            (dm.widthPixels - view.width - marginPx).coerceAtLeast(marginPx)
        }
        params.y = params.y.coerceIn(
            (48 * dm.density).roundToInt(),
            (dm.heightPixels - view.height - (80 * dm.density).roundToInt()).coerceAtLeast(100)
        )
        safeUpdateViewLayout()
    }

    private fun createPillBackground(fillColor: Int, strokeColor: Int, radiusPx: Float): GradientDrawable =
        GradientDrawable().apply {
            shape = GradientDrawable.RECTANGLE
            cornerRadius = radiusPx
            setColor(fillColor)
            setStroke((1.2f * resources.displayMetrics.density).roundToInt().coerceAtLeast(1), strokeColor)
        }

    private fun formatDuration(seconds: Double): String {
        val total = seconds.toInt().coerceAtLeast(0)
        val mins = total / 60
        val secs = total % 60
        return "%d:%02d".format(mins, secs)
    }

    private fun createNotificationChannel() {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val channel = NotificationChannel(
            CHANNEL_ID,
            getString(R.string.notif_channel_name),
            NotificationManager.IMPORTANCE_LOW
        ).apply {
            description = getString(R.string.notif_channel_desc)
            setShowBadge(false)
        }
        nm.createNotificationChannel(channel)
    }

    private fun buildNotification(isRecording: Boolean): Notification {
        val openIntent = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
        val stopIntent = PendingIntent.getService(
            this,
            1,
            Intent(this, FloatingPillService::class.java).setAction(ACTION_STOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )

        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_mic)
            .setContentTitle(if (isRecording) "AGVoice sedang merekam..." else "AGVoice Floating Pill aktif")
            .setContentText(if (isRecording) "Streaming ke Gemini Live" else "Tap pill di layar untuk mulai dikte")
            .setOngoing(true)
            .setSilent(true)
            .setContentIntent(openIntent)
            .addAction(0, "Matikan Pill", stopIntent)
            .build()
    }

    private fun startForegroundCompat(isMicrophone: Boolean) {
        currentFgsIsMic = isMicrophone
        val notif = buildNotification(isRecording = isMicrophone)
        val type = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            if (isMicrophone) {
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
            } else {
                ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE
            }
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            if (isMicrophone) ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE else 0
        } else {
            0
        }

        try {
            ServiceCompat.startForeground(this, NOTIFICATION_ID, notif, type)
        } catch (_: Exception) {
            // Fallback to specialUse if microphone type is momentarily restricted
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                runCatching {
                    ServiceCompat.startForeground(
                        this,
                        NOTIFICATION_ID,
                        notif,
                        ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE
                    )
                }
            }
        }
    }

    companion object {
        private const val CHANNEL_ID = "agvoice_floating_pill"
        private const val NOTIFICATION_ID = 4102
        const val ACTION_STOP = "com.agvoice.android.action.STOP_PILL"

        private val _isRunning = MutableStateFlow(false)
        val isRunning: StateFlow<Boolean> = _isRunning.asStateFlow()

        fun start(context: Context) {
            val intent = Intent(context, FloatingPillService::class.java)
            ContextCompat.startForegroundService(context, intent)
        }

        fun stop(context: Context) {
            context.stopService(Intent(context, FloatingPillService::class.java))
        }
    }
}
