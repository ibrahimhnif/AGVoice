package com.agvoice.android

import android.Manifest
import android.os.Build
import android.os.Bundle
import android.widget.Toast
import androidx.activity.ComponentActivity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.AccessibilityNew
import androidx.compose.material.icons.rounded.CheckCircle
import androidx.compose.material.icons.rounded.ContentCopy
import androidx.compose.material.icons.rounded.DeleteOutline
import androidx.compose.material.icons.rounded.GraphicEq
import androidx.compose.material.icons.rounded.History
import androidx.compose.material.icons.rounded.Home
import androidx.compose.material.icons.rounded.Keyboard
import androidx.compose.material.icons.rounded.Layers
import androidx.compose.material.icons.rounded.Mic
import androidx.compose.material.icons.rounded.Notifications
import androidx.compose.material.icons.rounded.RadioButtonUnchecked
import androidx.compose.material.icons.rounded.Refresh
import androidx.compose.material.icons.rounded.Settings
import androidx.compose.material.icons.rounded.Stop
import androidx.compose.material.icons.rounded.Visibility
import androidx.compose.material.icons.rounded.VisibilityOff
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.NavigationBarItemDefaults
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.darkColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.agvoice.android.core.GeminiDiscoveredModels
import com.agvoice.android.core.GeminiLiveProtocol
import com.agvoice.android.core.TranscriptionMode
import com.agvoice.android.data.AppSettingsSnapshot
import com.agvoice.android.data.HistoryItem
import com.agvoice.android.dictation.DeliveryResult
import com.agvoice.android.dictation.DictationSource
import com.agvoice.android.dictation.DictationState
import com.agvoice.android.service.AGVoiceAccessibilityService
import com.agvoice.android.service.FloatingPillService
import com.agvoice.android.ui.PermissionStatus
import com.agvoice.android.ui.PermissionUtils
import kotlinx.coroutines.launch
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

private val BgCanvas = Color(0xFF0D0F14)
private val CardSurface = Color(0xFF151923)
private val CardElevated = Color(0xFF1C2230)
private val HairlineBorder = Color(0xFF262E40)
private val AccentBlue = Color(0xFF4F8CFF)
private val AccentCoral = Color(0xFFFF5A5F)
private val AccentGreen = Color(0xFF22C55E)
private val TextPrimary = Color(0xFFF3F6FC)
private val TextSecondary = Color(0xFF9AA4B8)

class MainActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContent {
            AGVoiceTheme {
                AGVoiceRootScreen()
            }
        }
    }
}

@Composable
private fun AGVoiceTheme(content: @Composable () -> Unit) {
    val scheme = darkColorScheme(
        primary = AccentBlue,
        secondary = AccentCoral,
        background = BgCanvas,
        surface = CardSurface,
        onPrimary = Color.White,
        onSecondary = Color.White,
        onBackground = TextPrimary,
        onSurface = TextPrimary,
        outline = HairlineBorder
    )
    MaterialTheme(colorScheme = scheme, content = content)
}

@Composable
private fun AGVoiceRootScreen() {
    val context = LocalContext.current
    val app = remember { AGVoiceApplication.instance }
    val settingsSnapshot by app.settings.snapshot.collectAsState()
    val dictationState by app.dictationController.state.collectAsState()
    val pillRunning by FloatingPillService.isRunning.collectAsState()
    val accessibilityConnected by AGVoiceAccessibilityService.isConnected.collectAsState()

    var selectedTab by remember { mutableIntStateOf(0) }
    var permissionStatus by remember { mutableStateOf(PermissionUtils.checkStatus(context)) }
    var discoveredModels by remember { mutableStateOf<GeminiDiscoveredModels?>(null) }

    val lifecycleOwner = LocalLifecycleOwner.current
    DisposableEffect(lifecycleOwner) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) {
                permissionStatus = PermissionUtils.checkStatus(context)
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
    }

    LaunchedEffect(accessibilityConnected) {
        permissionStatus = PermissionUtils.checkStatus(context)
    }

    val micPermissionLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.RequestPermission()
    ) {
        permissionStatus = PermissionUtils.checkStatus(context)
    }

    val notifPermissionLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.RequestPermission()
    ) {
        permissionStatus = PermissionUtils.checkStatus(context)
    }

    Scaffold(
        containerColor = BgCanvas,
        bottomBar = {
            NavigationBar(
                containerColor = CardSurface,
                tonalElevation = 0.dp
            ) {
                val items = listOf(
                    Triple("Setup", Icons.Rounded.Home, 0),
                    Triple("History", Icons.Rounded.History, 1),
                    Triple("Settings", Icons.Rounded.Settings, 2)
                )
                items.forEach { (label, icon, index) ->
                    NavigationBarItem(
                        selected = selectedTab == index,
                        onClick = { selectedTab = index },
                        icon = { Icon(icon, contentDescription = label) },
                        label = { Text(label, fontSize = 11.sp) },
                        colors = NavigationBarItemDefaults.colors(
                            selectedIconColor = AccentBlue,
                            selectedTextColor = AccentBlue,
                            unselectedIconColor = TextSecondary,
                            unselectedTextColor = TextSecondary,
                            indicatorColor = AccentBlue.copy(alpha = 0.14f)
                        )
                    )
                }
            }
        }
    ) { innerPadding ->
        Box(
            modifier = Modifier
                .fillMaxSize()
                .padding(innerPadding)
        ) {
            when (selectedTab) {
                0 -> SetupTab(
                    settings = settingsSnapshot,
                    permissions = permissionStatus,
                    pillRunning = pillRunning,
                    dictationState = dictationState,
                    onRequestMic = { micPermissionLauncher.launch(Manifest.permission.RECORD_AUDIO) },
                    onRequestNotification = {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                            notifPermissionLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
                        }
                    },
                    onModelsDiscovered = { discoveredModels = it }
                )

                1 -> HistoryTab(
                    history = settingsSnapshot.history,
                    onCopy = { text ->
                        app.dictationController.copyToClipboard(text)
                        Toast.makeText(context, "Copied to clipboard", Toast.LENGTH_SHORT).show()
                    },
                    onClear = { app.settings.clearHistory() }
                )

                2 -> SettingsTab(
                    settings = settingsSnapshot,
                    discoveredModels = discoveredModels,
                    onModelsDiscovered = { discoveredModels = it }
                )
            }
        }
    }
}

@Composable
private fun SetupTab(
    settings: AppSettingsSnapshot,
    permissions: PermissionStatus,
    pillRunning: Boolean,
    dictationState: DictationState,
    onRequestMic: () -> Unit,
    onRequestNotification: () -> Unit,
    onModelsDiscovered: (GeminiDiscoveredModels) -> Unit
) {
    val context = LocalContext.current
    val app = remember { AGVoiceApplication.instance }
    val scope = rememberCoroutineScope()

    var apiKeyDraft by remember(settings.apiKey) { mutableStateOf(settings.apiKey) }
    var showApiKey by remember { mutableStateOf(false) }
    var testingKey by remember { mutableStateOf(false) }
    var keyTestMessage by remember { mutableStateOf<String?>(null) }
    var keyTestSuccess by remember { mutableStateOf(false) }

    var sandboxText by remember { mutableStateOf("") }

    val readyToDictate = settings.apiKey.isNotBlank() && permissions.hasMic

    Column(
        modifier = Modifier
            .fillMaxSize()
            .verticalScroll(rememberScrollState())
            .padding(horizontal = 16.dp, vertical = 14.dp),
        verticalArrangement = Arrangement.spacedBy(14.dp)
    ) {
        // --- Header ---
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween
        ) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Box(
                    modifier = Modifier
                        .size(40.dp)
                        .clip(RoundedCornerShape(12.dp))
                        .background(CardElevated),
                    contentAlignment = Alignment.Center
                ) {
                    Icon(
                        imageVector = Icons.Rounded.GraphicEq,
                        contentDescription = null,
                        tint = AccentCoral,
                        modifier = Modifier.size(24.dp)
                    )
                }
                Spacer(Modifier.width(12.dp))
                Column {
                    Text(
                        text = "AGVoice",
                        color = TextPrimary,
                        fontSize = 20.sp,
                        fontWeight = FontWeight.Bold
                    )
                    Text(
                        text = "Gemini Live · ${settings.mode.displayName}",
                        color = TextSecondary,
                        fontSize = 12.sp
                    )
                }
            }

            StatusPill(
                text = when {
                    readyToDictate -> "Ready"
                    settings.apiKey.isBlank() -> "Need API Key"
                    else -> "Need Mic"
                },
                color = if (readyToDictate) AccentGreen else AccentCoral
            )
        }

        // --- Gemini API Key Card ---
        SectionCard(title = "Gemini API Key") {
            Text(
                text = "Disimpan terenkripsi di Android Keystore. Dipakai langsung untuk real-time WebSocket Gemini Live.",
                color = TextSecondary,
                fontSize = 12.5.sp,
                lineHeight = 17.sp
            )
            Spacer(Modifier.height(10.dp))

            OutlinedTextField(
                value = apiKeyDraft,
                onValueChange = {
                    apiKeyDraft = it
                    app.settings.apiKey = it
                },
                modifier = Modifier.fillMaxWidth(),
                singleLine = true,
                placeholder = { Text("AIzaSy...", color = TextSecondary.copy(alpha = 0.6f)) },
                visualTransformation = if (showApiKey) VisualTransformation.None else PasswordVisualTransformation(),
                trailingIcon = {
                    IconButton(onClick = { showApiKey = !showApiKey }) {
                        Icon(
                            imageVector = if (showApiKey) Icons.Rounded.VisibilityOff else Icons.Rounded.Visibility,
                            contentDescription = "Toggle visibility",
                            tint = TextSecondary
                        )
                    }
                },
                colors = textFieldColors(),
                shape = RoundedCornerShape(12.dp)
            )

            Spacer(Modifier.height(10.dp))

            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(8.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Button(
                    onClick = {
                        app.settings.apiKey = apiKeyDraft.trim()
                        testingKey = true
                        keyTestMessage = null
                        scope.launch {
                            try {
                                val models = app.geminiClient.discoverModels(apiKeyDraft)
                                onModelsDiscovered(models)
                                keyTestSuccess = true
                                val topLive = models.liveModels.firstOrNull()?.modelId
                                keyTestMessage = "Connected! ${models.liveModels.size} Live models ditemukan" +
                                    (if (topLive != null) " (top: $topLive)" else "")
                            } catch (t: Throwable) {
                                keyTestSuccess = false
                                keyTestMessage = t.message ?: "Gagal cek API key"
                            } finally {
                                testingKey = false
                            }
                        }
                    },
                    enabled = !testingKey && apiKeyDraft.isNotBlank(),
                    colors = ButtonDefaults.buttonColors(containerColor = AccentBlue),
                    shape = RoundedCornerShape(10.dp)
                ) {
                    if (testingKey) {
                        CircularProgressIndicator(
                            modifier = Modifier.size(16.dp),
                            strokeWidth = 2.dp,
                            color = Color.White
                        )
                        Spacer(Modifier.width(8.dp))
                    } else {
                        Icon(Icons.Rounded.Refresh, contentDescription = null, modifier = Modifier.size(16.dp))
                        Spacer(Modifier.width(6.dp))
                    }
                    Text("Test & Fetch Models", fontSize = 13.sp)
                }
            }

            keyTestMessage?.let { msg ->
                Spacer(Modifier.height(8.dp))
                Text(
                    text = msg,
                    color = if (keyTestSuccess) AccentGreen else AccentCoral,
                    fontSize = 12.sp,
                    lineHeight = 16.sp
                )
            }
        }

        // --- Floating Pill & Permissions Card ---
        SectionCard(title = "Floating Pill & Voice Keyboard") {
            // 1. Microphone
            PermissionRow(
                icon = Icons.Rounded.Mic,
                title = "Microphone",
                subtitle = if (permissions.hasMic) "Aktif — siap rekam 16 kHz PCM" else "Wajib untuk dikte suara",
                granted = permissions.hasMic,
                actionLabel = "Grant",
                onAction = onRequestMic
            )

            HorizontalDivider(color = HairlineBorder, modifier = Modifier.padding(vertical = 10.dp))

            // 2. Floating Pill Overlay + Live Toggle
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Icon(
                    imageVector = Icons.Rounded.Layers,
                    contentDescription = null,
                    tint = if (pillRunning) AccentGreen else AccentBlue,
                    modifier = Modifier.size(22.dp)
                )
                Spacer(Modifier.width(12.dp))
                Column(modifier = Modifier.weight(1f)) {
                    Text("Floating Pill Overlay", color = TextPrimary, fontSize = 14.sp, fontWeight = FontWeight.SemiBold)
                    Text(
                        text = when {
                            !permissions.hasOverlay -> "Izinkan 'Display over other apps'"
                            pillRunning -> "Aktif di layar (tap = toggle, hold = PTT)"
                            else -> "Siap dinyalakan — melayang di atas semua app"
                        },
                        color = TextSecondary,
                        fontSize = 12.sp
                    )
                }
                if (!permissions.hasOverlay) {
                    OutlinedButton(
                        onClick = { PermissionUtils.openOverlaySettings(context) },
                        shape = RoundedCornerShape(10.dp),
                        border = BorderStroke(1.dp, AccentBlue),
                        contentPadding = PaddingValues(horizontal = 12.dp, vertical = 4.dp)
                    ) {
                        Text("Allow", color = AccentBlue, fontSize = 12.sp)
                    }
                } else {
                    Switch(
                        checked = pillRunning,
                        onCheckedChange = { enable ->
                            app.settings.floatingPillEnabled = enable
                            if (enable) {
                                FloatingPillService.start(context)
                            } else {
                                FloatingPillService.stop(context)
                            }
                        },
                        colors = SwitchDefaults.colors(
                            checkedThumbColor = Color.White,
                            checkedTrackColor = AccentGreen
                        )
                    )
                }
            }

            HorizontalDivider(color = HairlineBorder, modifier = Modifier.padding(vertical = 10.dp))

            // 3. Auto-Inject Accessibility
            PermissionRow(
                icon = Icons.Rounded.AccessibilityNew,
                title = "Auto-Inject (Accessibility)",
                subtitle = if (permissions.hasAccessibility) {
                    "Aktif — Floating Pill langsung ngetik ke kolom aktif"
                } else {
                    "Untuk Floating Pill auto-paste. Android 13+ sideload: buka App Info → ⋮ → Allow restricted settings dulu."
                },
                granted = permissions.hasAccessibility,
                actionLabel = "Open",
                onAction = { PermissionUtils.openAccessibilitySettings(context) }
            )
            if (!permissions.hasAccessibility && Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(start = 34.dp, top = 4.dp)
                ) {
                    TextButton(
                        onClick = { PermissionUtils.openAppDetailsSettings(context) },
                        contentPadding = PaddingValues(horizontal = 8.dp, vertical = 0.dp)
                    ) {
                        Text("Buka App Info (Allow restricted settings)", color = AccentBlue, fontSize = 12.sp)
                    }
                }
            }

            HorizontalDivider(color = HairlineBorder, modifier = Modifier.padding(vertical = 10.dp))

            // 4. Custom Voice Keyboard (IME)
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Icon(
                    imageVector = Icons.Rounded.Keyboard,
                    contentDescription = null,
                    tint = if (permissions.isVoiceKeyboardEnabled) AccentGreen else TextSecondary,
                    modifier = Modifier.size(22.dp)
                )
                Spacer(Modifier.width(12.dp))
                Column(modifier = Modifier.weight(1f)) {
                    Text("AGVoice Voice Keyboard", color = TextPrimary, fontSize = 14.sp, fontWeight = FontWeight.SemiBold)
                    Text(
                        text = if (permissions.isVoiceKeyboardEnabled) {
                            "Aktif — switch dari Gboard kapan saja tanpa perlu Accessibility"
                        } else {
                            "Aktifkan di pengaturan keyboard Android"
                        },
                        color = TextSecondary,
                        fontSize = 12.sp
                    )
                }
                if (permissions.isVoiceKeyboardEnabled) {
                    Icon(Icons.Rounded.CheckCircle, contentDescription = null, tint = AccentGreen, modifier = Modifier.size(20.dp))
                }
            }
            Spacer(Modifier.height(8.dp))
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(start = 34.dp),
                horizontalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                OutlinedButton(
                    onClick = { PermissionUtils.openInputMethodSettings(context) },
                    shape = RoundedCornerShape(10.dp),
                    border = BorderStroke(1.dp, HairlineBorder),
                    contentPadding = PaddingValues(horizontal = 12.dp, vertical = 6.dp)
                ) {
                    Text("Enable Keyboard", color = TextPrimary, fontSize = 12.sp)
                }
                if (permissions.isVoiceKeyboardEnabled) {
                    Button(
                        onClick = { PermissionUtils.showInputMethodPicker(context) },
                        colors = ButtonDefaults.buttonColors(containerColor = CardElevated),
                        shape = RoundedCornerShape(10.dp),
                        contentPadding = PaddingValues(horizontal = 12.dp, vertical = 6.dp)
                    ) {
                        Text("Switch Keyboard", color = AccentBlue, fontSize = 12.sp)
                    }
                }
            }

            // 5. Notifications (Android 13+)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU && !permissions.hasNotification) {
                HorizontalDivider(color = HairlineBorder, modifier = Modifier.padding(vertical = 10.dp))
                PermissionRow(
                    icon = Icons.Rounded.Notifications,
                    title = "Notifications (Optional)",
                    subtitle = "Untuk status notifikasi Floating Pill di Android 13+",
                    granted = false,
                    actionLabel = "Allow",
                    onAction = onRequestNotification
                )
            }

            HorizontalDivider(color = HairlineBorder, modifier = Modifier.padding(vertical = 10.dp))

            ToggleRow(
                title = "Auto-Send (Chat / Gowes)",
                subtitle = if (settings.autoSendEnabled) {
                    "Aktif — langsung klik Send / Enter setelah dikte"
                } else {
                    "Mati — tetap bisa pakai suara 'kirim sekarang' / 'send now'"
                },
                checked = settings.autoSendEnabled,
                onCheckedChange = { app.settings.autoSendEnabled = it }
            )
        }

        // --- Live Test Pad ---
        SectionCard(title = "Quick Dictation Test") {
            val isRecordingHere = dictationState is DictationState.Recording &&
                dictationState.source == DictationSource.IN_APP_SANDBOX
            val isFinalizingHere = dictationState is DictationState.Finalizing &&
                dictationState.source == DictationSource.IN_APP_SANDBOX

            OutlinedTextField(
                value = sandboxText,
                onValueChange = { sandboxText = it },
                modifier = Modifier
                    .fillMaxWidth()
                    .height(104.dp),
                placeholder = {
                    Text(
                        "Tes bicara di sini (atau switch ke AGVoice Keyboard)...",
                        color = TextSecondary.copy(alpha = 0.6f),
                        fontSize = 13.sp
                    )
                },
                colors = textFieldColors(),
                shape = RoundedCornerShape(12.dp)
            )

            val recordingSandbox = (dictationState as? DictationState.Recording)
                ?.takeIf { it.source == DictationSource.IN_APP_SANDBOX }
            if (recordingSandbox != null && recordingSandbox.livePreview.isNotBlank()) {
                Spacer(Modifier.height(6.dp))
                Text(
                    text = "Live: ${recordingSandbox.livePreview}",
                    color = AccentBlue,
                    fontSize = 12.sp
                )
            } else if (dictationState is DictationState.ErrorBanner) {
                Spacer(Modifier.height(6.dp))
                Text(
                    text = dictationState.message,
                    color = AccentCoral,
                    fontSize = 12.sp
                )
            }

            Spacer(Modifier.height(10.dp))

            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(10.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Button(
                    onClick = {
                        when {
                            isRecordingHere -> app.dictationController.stopAndFinish()
                            isFinalizingHere -> Unit
                            else -> app.dictationController.startDictation(
                                source = DictationSource.IN_APP_SANDBOX,
                                onDeliverText = { resultText, shouldAutoSend ->
                                    if (resultText.isNotEmpty()) {
                                        sandboxText = if (sandboxText.isBlank()) {
                                            resultText
                                        } else {
                                            val sep = if (sandboxText.endsWith(" ") || sandboxText.endsWith("\n")) "" else " "
                                            sandboxText + sep + resultText
                                        }
                                    }
                                    if (shouldAutoSend) DeliveryResult.SENT else DeliveryResult.INSERTED
                                }
                            )
                        }
                    },
                    enabled = !isFinalizingHere,
                    colors = ButtonDefaults.buttonColors(
                        containerColor = if (isRecordingHere) AccentCoral else AccentBlue
                    ),
                    shape = RoundedCornerShape(12.dp),
                    modifier = Modifier.weight(1f)
                ) {
                    Icon(
                        imageVector = if (isRecordingHere) Icons.Rounded.Stop else Icons.Rounded.Mic,
                        contentDescription = null,
                        modifier = Modifier.size(18.dp)
                    )
                    Spacer(Modifier.width(8.dp))
                    Text(
                        text = when {
                            isRecordingHere -> "Stop & Transcribe"
                            isFinalizingHere -> "Finishing..."
                            else -> "Tap to Test Mic"
                        },
                        fontWeight = FontWeight.SemiBold
                    )
                }

                if (sandboxText.isNotEmpty()) {
                    OutlinedButton(
                        onClick = { sandboxText = "" },
                        shape = RoundedCornerShape(12.dp),
                        border = BorderStroke(1.dp, HairlineBorder)
                    ) {
                        Text("Clear", color = TextSecondary, fontSize = 13.sp)
                    }
                }
            }
        }

        Spacer(Modifier.height(12.dp))
    }
}

@Composable
private fun HistoryTab(
    history: List<HistoryItem>,
    onCopy: (String) -> Unit,
    onClear: () -> Unit
) {
    val formatter = remember { SimpleDateFormat("dd MMM, HH:mm", Locale.getDefault()) }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .padding(horizontal = 16.dp, vertical = 14.dp)
    ) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween
        ) {
            Text("Dictation History", color = TextPrimary, fontSize = 20.sp, fontWeight = FontWeight.Bold)
            if (history.isNotEmpty()) {
                TextButton(onClick = onClear) {
                    Icon(Icons.Rounded.DeleteOutline, contentDescription = null, tint = AccentCoral, modifier = Modifier.size(16.dp))
                    Spacer(Modifier.width(4.dp))
                    Text("Clear", color = AccentCoral, fontSize = 13.sp)
                }
            }
        }

        Spacer(Modifier.height(10.dp))

        if (history.isEmpty()) {
            Box(
                modifier = Modifier.fillMaxSize(),
                contentAlignment = Alignment.Center
            ) {
                Column(horizontalAlignment = Alignment.CenterHorizontally) {
                    Icon(
                        imageVector = Icons.Rounded.History,
                        contentDescription = null,
                        tint = TextSecondary.copy(alpha = 0.45f),
                        modifier = Modifier.size(44.dp)
                    )
                    Spacer(Modifier.height(10.dp))
                    Text("Belum ada riwayat dikte", color = TextSecondary, fontSize = 14.sp)
                }
            }
        } else {
            LazyColumn(
                verticalArrangement = Arrangement.spacedBy(10.dp),
                contentPadding = PaddingValues(bottom = 16.dp)
            ) {
                items(history, key = { it.id }) { item ->
                    Surface(
                        color = CardSurface,
                        shape = RoundedCornerShape(14.dp),
                        border = BorderStroke(1.dp, HairlineBorder)
                    ) {
                        Column(modifier = Modifier.padding(14.dp)) {
                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.SpaceBetween
                            ) {
                                Row(verticalAlignment = Alignment.CenterVertically) {
                                    StatusPill(item.mode.shortBadge, AccentBlue)
                                    Spacer(Modifier.width(8.dp))
                                    Text(
                                        text = "${formatter.format(Date(item.timestampMs))} · %.1fs".format(item.durationSeconds),
                                        color = TextSecondary,
                                        fontSize = 11.5.sp
                                    )
                                }
                                IconButton(
                                    onClick = { onCopy(item.text) },
                                    modifier = Modifier.size(28.dp)
                                ) {
                                    Icon(
                                        imageVector = Icons.Rounded.ContentCopy,
                                        contentDescription = "Copy",
                                        tint = TextSecondary,
                                        modifier = Modifier.size(16.dp)
                                    )
                                }
                            }
                            Spacer(Modifier.height(8.dp))
                            Text(
                                text = item.text,
                                color = TextPrimary,
                                fontSize = 14.sp,
                                lineHeight = 20.sp
                            )
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun SettingsTab(
    settings: AppSettingsSnapshot,
    discoveredModels: GeminiDiscoveredModels?,
    onModelsDiscovered: (GeminiDiscoveredModels) -> Unit
) {
    val app = remember { AGVoiceApplication.instance }
    val scope = rememberCoroutineScope()

    var liveModelDraft by remember(settings.liveModelId) { mutableStateOf(settings.liveModelId) }
    var cleanupModelDraft by remember(settings.cleanupModelId) { mutableStateOf(settings.cleanupModelId) }
    var vocabDraft by remember(settings.customVocabulary) { mutableStateOf(settings.customVocabulary) }
    var loadingModels by remember { mutableStateOf(false) }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .verticalScroll(rememberScrollState())
            .padding(horizontal = 16.dp, vertical = 14.dp),
        verticalArrangement = Arrangement.spacedBy(14.dp)
    ) {
        Text("Settings", color = TextPrimary, fontSize = 20.sp, fontWeight = FontWeight.Bold)

        // --- Transcription Mode ---
        SectionCard(title = "Transcription Mode") {
            TranscriptionMode.entries.forEachIndexed { idx, mode ->
                val selected = settings.mode == mode
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(10.dp))
                        .background(if (selected) AccentBlue.copy(alpha = 0.14f) else Color.Transparent)
                        .clickable { app.settings.mode = mode }
                        .padding(horizontal = 10.dp, vertical = 10.dp),
                    verticalAlignment = Alignment.Top
                ) {
                    Icon(
                        imageVector = if (selected) Icons.Rounded.CheckCircle else Icons.Rounded.RadioButtonUnchecked,
                        contentDescription = null,
                        tint = if (selected) AccentBlue else TextSecondary,
                        modifier = Modifier
                            .padding(top = 2.dp)
                            .size(18.dp)
                    )
                    Spacer(Modifier.width(10.dp))
                    Column {
                        Text(mode.displayName, color = TextPrimary, fontSize = 14.sp, fontWeight = FontWeight.SemiBold)
                        Text(mode.summary, color = TextSecondary, fontSize = 12.sp, lineHeight = 16.sp)
                    }
                }
                if (idx < TranscriptionMode.entries.lastIndex) {
                    Spacer(Modifier.height(4.dp))
                }
            }
        }

        // --- Gemini Models ---
        SectionCard(title = "Gemini Models") {
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically
            ) {
                Text("Live Streaming Model", color = TextSecondary, fontSize = 12.sp)
                TextButton(
                    enabled = !loadingModels && settings.apiKey.isNotBlank(),
                    onClick = {
                        loadingModels = true
                        scope.launch {
                            runCatching { app.geminiClient.discoverModels(settings.apiKey) }
                                .onSuccess { onModelsDiscovered(it) }
                            loadingModels = false
                        }
                    },
                    contentPadding = PaddingValues(horizontal = 8.dp, vertical = 0.dp)
                ) {
                    Text(if (loadingModels) "Fetching..." else "Refresh list", color = AccentBlue, fontSize = 12.sp)
                }
            }

            OutlinedTextField(
                value = liveModelDraft,
                onValueChange = {
                    liveModelDraft = it
                    app.settings.liveModelId = it
                },
                modifier = Modifier.fillMaxWidth(),
                singleLine = true,
                placeholder = { Text(GeminiLiveProtocol.DEFAULT_LIVE_MODEL_ID) },
                colors = textFieldColors(),
                shape = RoundedCornerShape(10.dp)
            )

            discoveredModels?.liveModels?.take(4)?.takeIf { it.isNotEmpty() }?.let { liveList ->
                Spacer(Modifier.height(6.dp))
                Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    liveList.forEach { m ->
                        Text(
                            text = "• ${m.modelId}",
                            color = if (m.modelId == liveModelDraft) AccentBlue else TextSecondary,
                            fontSize = 12.sp,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier
                                .fillMaxWidth()
                                .clickable {
                                    liveModelDraft = m.modelId
                                    app.settings.liveModelId = m.modelId
                                }
                                .padding(vertical = 3.dp)
                        )
                    }
                }
            }

            Spacer(Modifier.height(12.dp))
            Text("Formal / Cleanup REST Model", color = TextSecondary, fontSize = 12.sp)
            Spacer(Modifier.height(4.dp))
            OutlinedTextField(
                value = cleanupModelDraft,
                onValueChange = {
                    cleanupModelDraft = it
                    app.settings.cleanupModelId = it
                },
                modifier = Modifier.fillMaxWidth(),
                singleLine = true,
                placeholder = { Text(GeminiLiveProtocol.DEFAULT_CLEANUP_MODEL_ID) },
                colors = textFieldColors(),
                shape = RoundedCornerShape(10.dp)
            )

            discoveredModels?.cleanupModels?.take(4)?.takeIf { it.isNotEmpty() }?.let { list ->
                Spacer(Modifier.height(6.dp))
                Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    list.forEach { m ->
                        Text(
                            text = "• ${m.modelId}",
                            color = if (m.modelId == cleanupModelDraft) AccentBlue else TextSecondary,
                            fontSize = 12.sp,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier
                                .fillMaxWidth()
                                .clickable {
                                    cleanupModelDraft = m.modelId
                                    app.settings.cleanupModelId = m.modelId
                                }
                                .padding(vertical = 3.dp)
                        )
                    }
                }
            }
        }

        // --- Custom Vocabulary ---
        SectionCard(title = "Custom Vocabulary") {
            Text(
                text = "Kata khusus / nama brand / istilah teknis (pisahkan dengan koma atau baris baru).",
                color = TextSecondary,
                fontSize = 12.sp
            )
            Spacer(Modifier.height(8.dp))
            OutlinedTextField(
                value = vocabDraft,
                onValueChange = {
                    vocabDraft = it
                    app.settings.customVocabulary = it
                },
                modifier = Modifier
                    .fillMaxWidth()
                    .height(88.dp),
                placeholder = { Text("AGVoice, Antigravity, Kubernetes, SwiftUI", color = TextSecondary.copy(alpha = 0.6f)) },
                colors = textFieldColors(),
                shape = RoundedCornerShape(10.dp)
            )
        }

        // --- Behavior ---
        SectionCard(title = "Auto-Send & Voice Trigger") {
            ToggleRow(
                title = "Auto-Send after Dictation",
                subtitle = "Otomatis klik Send / Enter setelah selesai bicara (cocok buat WhatsApp, ChatGPT, TickTick, atau saat gowes)",
                checked = settings.autoSendEnabled,
                onCheckedChange = { app.settings.autoSendEnabled = it }
            )
            HorizontalDivider(color = HairlineBorder, modifier = Modifier.padding(vertical = 8.dp))
            ToggleRow(
                title = "Voice Send Trigger",
                subtitle = "Akhiri kalimat dengan 'kirim sekarang', 'kirim aja', atau 'send now' untuk langsung kirim walau Auto-Send OFF",
                checked = settings.voiceSendTriggerEnabled,
                onCheckedChange = { app.settings.voiceSendTriggerEnabled = it }
            )
        }

        SectionCard(title = "Behavior") {
            ToggleRow(
                title = "Haptic Feedback",
                subtitle = "Getar halus saat mulai & selesai merekam",
                checked = settings.hapticFeedbackEnabled,
                onCheckedChange = { app.settings.hapticFeedbackEnabled = it }
            )
            HorizontalDivider(color = HairlineBorder, modifier = Modifier.padding(vertical = 8.dp))
            ToggleRow(
                title = "Smart Auto-Space",
                subtitle = "Tambahkan spasi otomatis sebelum teks baru bila dibutuhkan",
                checked = settings.autoSpaceEnabled,
                onCheckedChange = { app.settings.autoSpaceEnabled = it }
            )
            HorizontalDivider(color = HairlineBorder, modifier = Modifier.padding(vertical = 8.dp))
            ToggleRow(
                title = "Clipboard Fallback",
                subtitle = "Salin ke clipboard jika tidak ada kolom teks aktif",
                checked = settings.copyToClipboardFallback,
                onCheckedChange = { app.settings.copyToClipboardFallback = it }
            )
        }

        Spacer(Modifier.height(12.dp))
    }
}

@Composable
private fun SectionCard(
    title: String,
    content: @Composable () -> Unit
) {
    Surface(
        color = CardSurface,
        shape = RoundedCornerShape(16.dp),
        border = BorderStroke(1.dp, HairlineBorder),
        modifier = Modifier.fillMaxWidth()
    ) {
        Column(modifier = Modifier.padding(16.dp)) {
            Text(
                text = title,
                color = TextPrimary,
                fontSize = 14.5.sp,
                fontWeight = FontWeight.SemiBold
            )
            Spacer(Modifier.height(10.dp))
            content()
        }
    }
}

@Composable
private fun PermissionRow(
    icon: ImageVector,
    title: String,
    subtitle: String,
    granted: Boolean,
    actionLabel: String,
    onAction: () -> Unit
) {
    Row(
        modifier = Modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Icon(
            imageVector = icon,
            contentDescription = null,
            tint = if (granted) AccentGreen else TextSecondary,
            modifier = Modifier.size(22.dp)
        )
        Spacer(Modifier.width(12.dp))
        Column(modifier = Modifier.weight(1f)) {
            Text(title, color = TextPrimary, fontSize = 14.sp, fontWeight = FontWeight.SemiBold)
            Text(subtitle, color = TextSecondary, fontSize = 12.sp, lineHeight = 16.sp)
        }
        Spacer(Modifier.width(8.dp))
        if (granted) {
            Icon(
                imageVector = Icons.Rounded.CheckCircle,
                contentDescription = "Granted",
                tint = AccentGreen,
                modifier = Modifier.size(20.dp)
            )
        } else {
            OutlinedButton(
                onClick = onAction,
                shape = RoundedCornerShape(10.dp),
                border = BorderStroke(1.dp, AccentBlue),
                contentPadding = PaddingValues(horizontal = 12.dp, vertical = 4.dp)
            ) {
                Text(actionLabel, color = AccentBlue, fontSize = 12.sp)
            }
        }
    }
}

@Composable
private fun ToggleRow(
    title: String,
    subtitle: String,
    checked: Boolean,
    onCheckedChange: (Boolean) -> Unit
) {
    Row(
        modifier = Modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Column(modifier = Modifier.weight(1f)) {
            Text(title, color = TextPrimary, fontSize = 14.sp, fontWeight = FontWeight.Medium)
            Text(subtitle, color = TextSecondary, fontSize = 12.sp)
        }
        Spacer(Modifier.width(8.dp))
        Switch(
            checked = checked,
            onCheckedChange = onCheckedChange,
            colors = SwitchDefaults.colors(
                checkedThumbColor = Color.White,
                checkedTrackColor = AccentBlue
            )
        )
    }
}

@Composable
private fun StatusPill(text: String, color: Color) {
    Row(
        modifier = Modifier
            .clip(CircleShape)
            .background(color.copy(alpha = 0.14f))
            .padding(horizontal = 10.dp, vertical = 4.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Box(
            modifier = Modifier
                .size(6.dp)
                .clip(CircleShape)
                .background(color)
        )
        Spacer(Modifier.width(6.dp))
        Text(
            text = text,
            color = color,
            fontSize = 11.5.sp,
            fontWeight = FontWeight.SemiBold
        )
    }
}

@Composable
private fun textFieldColors() = OutlinedTextFieldDefaults.colors(
    focusedBorderColor = AccentBlue,
    unfocusedBorderColor = HairlineBorder,
    focusedTextColor = TextPrimary,
    unfocusedTextColor = TextPrimary,
    cursorColor = AccentBlue,
    focusedContainerColor = CardElevated,
    unfocusedContainerColor = CardElevated
)
