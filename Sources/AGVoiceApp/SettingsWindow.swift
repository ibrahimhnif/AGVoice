import AGVoiceCore
import AppKit
import SwiftUI

public enum SettingsTab: Hashable {
    case general
    case remote
    case transcription
    case permissions
}

@MainActor
public final class SettingsWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let coordinator: DictationCoordinator
    private let tabState = SettingsTabState()

    public init(coordinator: DictationCoordinator) {
        self.coordinator = coordinator
        super.init()
    }

    public func show(tab: SettingsTab = .general) {
        tabState.selectedTab = tab
        coordinator.refreshPermissions()

        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let rootView = SettingsRootView(coordinator: coordinator, tabState: tabState)
        let hosting = NSHostingView(rootView: rootView)

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.minSize = NSSize(width: 560, height: 600)
        win.title = "AGVoice Settings"
        win.contentView = hosting
        win.center()
        win.isReleasedWhenClosed = false
        win.delegate = self

        self.window = win
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    public func windowWillClose(_ notification: Notification) {
        coordinator.hotkeyMonitor.isSuspended = false
    }
}

@MainActor
private final class SettingsTabState: ObservableObject {
    @Published var selectedTab: SettingsTab = .general
}

private struct SettingsRootView: View {
    @ObservedObject var coordinator: DictationCoordinator
    @ObservedObject var tabState: SettingsTabState

    var body: some View {
        TabView(selection: $tabState.selectedTab) {
            GeneralSettingsTab(
                settings: coordinator.settings,
                hotkeyMonitor: coordinator.hotkeyMonitor
            )
            .tabItem {
                Label("General", systemImage: "gearshape")
            }
            .tag(SettingsTab.general)

            RemoteSettingsTab(
                coordinator: coordinator,
                settings: coordinator.settings
            )
            .tabItem {
                Label("Remote", systemImage: "antenna.radiowaves.left.and.right")
            }
            .tag(SettingsTab.remote)

            TranscriptionSettingsTab(
                coordinator: coordinator,
                settings: coordinator.settings
            )
            .tabItem {
                Label("Transcription", systemImage: "waveform")
            }
            .tag(SettingsTab.transcription)

            PermissionsSettingsTab(coordinator: coordinator, settings: coordinator.settings)
                .tabItem {
                    Label("Setup & Engine", systemImage: "checkmark.shield")
                }
                .tag(SettingsTab.permissions)
        }
        .padding(16)
        .frame(minWidth: 560, idealWidth: 600, minHeight: 600, idealHeight: 700)
    }
}

private enum ShortcutCaptureTarget {
    case dictation
    case conversation
}

private struct GeneralSettingsTab: View {
    @ObservedObject var settings: AppSettings
    let hotkeyMonitor: HotkeyMonitor
    @State private var capturingTarget: ShortcutCaptureTarget?
    @State private var pendingSoloModifier: HotkeyShortcut?
    @State private var eventMonitor: Any?

    var body: some View {
        Form {
            Section("Global Shortcut (Hybrid Push-to-Talk & Toggle)") {
                HStack {
                    Text("Dictation Hotkey")
                    Spacer()
                    Button(captureButtonTitle(for: .dictation)) {
                        if capturingTarget == .dictation {
                            stopCapturing()
                        } else {
                            startCapturing(.dictation)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(capturingTarget == .dictation ? .orange : .accentColor)
                }

                HStack(spacing: 6) {
                    Text("Presets:")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    dictationPresetButton("Right ⌃", shortcut: .rightControl)
                    dictationPresetButton("⌥Space", shortcut: .optionSpace)
                    dictationPresetButton("Fn", shortcut: .fnKey)
                    Spacer()
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Push-to-Talk Hold Threshold")
                        Spacer()
                        Text("\(Int(settings.holdThresholdSeconds * 1000)) ms")
                            .monospacedDigit()
                            .foregroundColor(.secondary)
                    }
                    Slider(value: $settings.holdThresholdSeconds, in: 0.15...0.60, step: 0.05)
                    Text("Tap quicker than threshold = Toggle start/stop. Hold longer = Push-to-Talk.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Section("Hands-Free Live Chat (Pinned Target)") {
                HStack {
                    Text("Pin / Live Chat Hotkey")
                    Spacer()
                    Button(captureButtonTitle(for: .conversation)) {
                        if capturingTarget == .conversation {
                            stopCapturing()
                        } else {
                            startCapturing(.conversation)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(capturingTarget == .conversation ? .orange : .green)
                }

                HStack(spacing: 6) {
                    Text("Presets:")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    conversationPresetButton("Right ⌥", shortcut: .rightOption)
                    conversationPresetButton("Fn", shortcut: .fnKey)
                    conversationPresetButton("None", shortcut: nil)
                    Spacer()
                }

                Picker("Live Chat Input Microphone", selection: $settings.conversationMicSource) {
                    ForEach(ConversationMicSource.allCases) { src in
                        Text(src.displayName).tag(src)
                    }
                }
                Toggle("Also allow double-tap \(settings.shortcut.displayString) to Pin / Unpin", isOn: $settings.allowDoubleTapConversation)
                Toggle("Auto-press Enter when sending to pinned textbox", isOn: $settings.conversationAutoEnter)
                Toggle("Typing guard (hold send while typing in another app)", isOn: $settings.conversationTypingGuard)

                HStack {
                    Text("Silence Pause Before Evaluating")
                    Spacer()
                    Text(String(format: "%.1f s", settings.conversationSilenceSeconds))
                        .monospacedDigit()
                        .foregroundColor(.secondary)
                }
                Slider(value: $settings.conversationSilenceSeconds, in: 0.7...2.5, step: 0.1)

                HStack {
                    Text("Auto-Send Countdown")
                    Spacer()
                    Text(String(format: "%.1f s", settings.conversationCountdownSeconds))
                        .monospacedDigit()
                        .foregroundColor(.secondary)
                }
                Slider(value: $settings.conversationCountdownSeconds, in: 0.5...3.0, step: 0.25)
            }

            Section("Behavior") {
                Toggle("Always show mini floating pill (Wispr Flow style)", isOn: $settings.alwaysShowFloatingPill)
                Toggle("Auto-paste into active app (Cmd+V)", isOn: $settings.autoPasteEnabled)
                Toggle("Restore previous clipboard after paste", isOn: $settings.restoreClipboardEnabled)
                    .disabled(!settings.autoPasteEnabled)
                Toggle("Play subtle start/stop sound cues", isOn: $settings.soundFeedbackEnabled)
                Toggle(
                    "Launch AGVoice at login",
                    isOn: Binding(
                        get: { settings.launchAtLoginEnabled },
                        set: { settings.launchAtLoginEnabled = $0 }
                    )
                )
            }
        }
        .formStyle(.grouped)
        .onDisappear {
            stopCapturing()
        }
    }

    private func captureButtonTitle(for target: ShortcutCaptureTarget) -> String {
        if capturingTarget == target {
            if let pending = pendingSoloModifier {
                return "Release \(pending.displayString) or add key…"
            }
            return "Press key / modifier… (Esc cancels)"
        }
        switch target {
        case .dictation:
            return settings.shortcut.displayString
        case .conversation:
            return settings.conversationShortcut?.displayString ?? "Not Set (Double-tap)"
        }
    }

    @ViewBuilder
    private func dictationPresetButton(_ title: String, shortcut: HotkeyShortcut) -> some View {
        Button(title) {
            stopCapturing()
            settings.shortcut = shortcut
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(settings.shortcut == shortcut)
    }

    @ViewBuilder
    private func conversationPresetButton(_ title: String, shortcut: HotkeyShortcut?) -> some View {
        Button(title) {
            stopCapturing()
            settings.conversationShortcut = shortcut
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(settings.conversationShortcut == shortcut)
    }

    private func startCapturing(_ target: ShortcutCaptureTarget) {
        stopCapturing()
        capturingTarget = target
        pendingSoloModifier = nil
        hotkeyMonitor.isSuspended = true

        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { event in
            if event.type == .flagsChanged {
                handleFlagsChangedCapture(event, target: target)
                return event
            }

            pendingSoloModifier = nil
            if event.keyCode == 53 { // Esc cancels
                stopCapturing()
                return nil
            }

            let cgFlags = cgEventFlags(from: event.modifierFlags, includeFn: false)
            let isFunctionKey = [96, 97, 98, 99, 100, 101, 103, 109, 111, 118, 120, 122].contains(Int(event.keyCode))
            guard !cgFlags.isEmpty || isFunctionKey else {
                NSSound.beep()
                return nil
            }

            let captured = HotkeyShortcut(keyCode: event.keyCode, modifiers: cgFlags, isSoloModifier: false)
            applyCapturedShortcut(captured, target: target)
            stopCapturing()
            return nil
        }
    }

    private func handleFlagsChangedCapture(_ event: NSEvent, target: ShortcutCaptureTarget) {
        guard let solo = HotkeyShortcut.soloModifier(keyCode: event.keyCode) else { return }
        let cgFlags = cgEventFlags(from: event.modifierFlags, includeFn: true)

        if solo.matchesSoloModifierDown(keyCode: event.keyCode, flags: cgFlags) {
            pendingSoloModifier = solo
        } else if let pending = pendingSoloModifier,
                  pending.keyCode == event.keyCode,
                  pending.matchesSoloModifierUp(keyCode: event.keyCode, flags: cgFlags) {
            applyCapturedShortcut(pending, target: target)
            stopCapturing()
        } else {
            pendingSoloModifier = nil
        }
    }

    private func applyCapturedShortcut(_ shortcut: HotkeyShortcut, target: ShortcutCaptureTarget) {
        switch target {
        case .dictation:
            settings.shortcut = shortcut
        case .conversation:
            settings.conversationShortcut = shortcut
        }
    }

    private func stopCapturing() {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
        pendingSoloModifier = nil
        capturingTarget = nil
        hotkeyMonitor.isSuspended = false
    }

    private func cgEventFlags(from flags: NSEvent.ModifierFlags, includeFn: Bool) -> CGEventFlags {
        var result: CGEventFlags = []
        if flags.contains(.command) { result.insert(.maskCommand) }
        if flags.contains(.option) { result.insert(.maskAlternate) }
        if flags.contains(.control) { result.insert(.maskControl) }
        if flags.contains(.shift) { result.insert(.maskShift) }
        if includeFn && flags.contains(.function) { result.insert(.maskSecondaryFn) }
        return result
    }
}

private enum RemoteCaptureSlot: Equatable {
    case pinTap
    case pinHold
    case cancelTap
    case cancelHold
}

private struct RemoteSettingsTab: View {
    @ObservedObject var coordinator: DictationCoordinator
    @ObservedObject var settings: AppSettings
    @State private var capturingSlot: RemoteCaptureSlot?
    @State private var eventMonitor: Any?
    @State private var voices: [TTSVoiceOption] = [TTSVoiceOption(id: "", label: "System Default")]
    @State private var testSpeakText: String = "Kerjaan udah selesai bro, semua unit test hijau."
    @State private var copiedHint: String? = nil
    @State private var liveDebug: RemoteHookDebugSnapshot? = nil
    @State private var debugTimer: Timer? = nil

    var body: some View {
        Form {
            Section("AGVoice Remote · Live Status & Telemetry") {
                HStack(spacing: 8) {
                    Circle()
                        .fill(coordinator.bleRemoteConnected ? Color.green : Color.secondary.opacity(0.5))
                        .frame(width: 9, height: 9)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(coordinator.bleRemoteConnected
                             ? (coordinator.bleRemote.deviceName ?? "AGVoice-Remote")
                             : coordinator.bleRemoteStatus)
                            .font(.system(size: 13, weight: .semibold))
                        if coordinator.bleRemoteConnected {
                            Text(telemetrySummaryLine)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    Spacer()
                    Button("Reconnect") {
                        coordinator.reconnectBLERemote()
                    }
                    .controlSize(.small)
                    Button("Test Chime") {
                        coordinator.testBLERemoteChime()
                    }
                    .controlSize(.small)
                    .disabled(!coordinator.bleRemoteConnected)
                }

                if let telem = coordinator.bleRemoteTelemetry, coordinator.bleRemoteConnected {
                    HStack(spacing: 8) {
                        Text("Live Mic Meter")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(Color.secondary.opacity(0.2))
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(telem.isMicStreaming ? Color.green : Color.blue.opacity(0.6))
                                    .frame(width: max(4, geo.size.width * CGFloat(telem.normalizedMicLevel)))
                            }
                        }
                        .frame(height: 8)
                        Text(telem.isMicStreaming ? "LIVE" : "IDLE")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundColor(telem.isMicStreaming ? .green : .secondary)
                    }
                }

                Toggle("Auto-connect to AGVoice-Remote over BLE", isOn: $settings.bleRemoteEnabled)
            }

            Section("ESP32 Audio & Live Chat Mic (Synced to Device NVS)") {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("ESP32 Mic Gain (INMP441)")
                        Spacer()
                        Text(String(format: "%.1fx", settings.remoteMicGain))
                            .monospacedDigit()
                            .foregroundColor(.secondary)
                    }
                    Slider(value: $settings.remoteMicGain, in: 1.0...16.0, step: 0.5)
                    Text("Recommended 5.0x – 8.0x. Syncs live to ESP32 and persists across reboots.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Picker("ESP32 Mic Noise Reduction (DSP)", selection: $settings.remoteNoiseReduction) {
                    ForEach(RemoteNoiseReductionMode.allCases) { nr in
                        Text(nr.displayName).tag(nr)
                    }
                }
                Text("Runs in real-time on ESP32-S3: 100 Hz high-pass filter + adaptive noise gate + soft limiter.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Earphone / Speaker Volume (GY-PCM5102)")
                        Spacer()
                        Text("\(settings.remoteSpeakerVolume)%")
                            .monospacedDigit()
                            .foregroundColor(.secondary)
                    }
                    Slider(
                        value: Binding(
                            get: { Double(settings.remoteSpeakerVolume) },
                            set: { settings.remoteSpeakerVolume = Int($0.rounded()) }
                        ),
                        in: 0...100,
                        step: 5
                    )
                }

                Picker("Live Chat (Pin Box) Mic Source", selection: $settings.conversationMicSource) {
                    ForEach(ConversationMicSource.allCases) { src in
                        Text(src.displayName).tag(src)
                    }
                }
                Text("When set to Auto or Remote BLE, pinned Live Chat listens directly from the ESP32 microphone.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("Hardware Button Configurator") {
                HStack {
                    Circle().fill(Color.orange).frame(width: 10, height: 10)
                    Text("Top Button (Orange — Mic)")
                        .font(.system(size: 12.5, weight: .medium))
                    Spacer()
                    Picker("", selection: $settings.remotePTTMode) {
                        ForEach(RemotePTTMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 245)
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Hold Threshold (PTT & Button Hold)")
                        Spacer()
                        Text("\(settings.remoteHoldThresholdMs) ms")
                            .monospacedDigit()
                            .foregroundColor(.secondary)
                    }
                    Slider(
                        value: Binding(
                            get: { Double(settings.remoteHoldThresholdMs) },
                            set: { settings.remoteHoldThresholdMs = Int($0.rounded()) }
                        ),
                        in: 150...600,
                        step: 25
                    )
                }

                remoteActionRow(
                    dotColor: .blue,
                    title: "Left Button (Blue) — Tap",
                    slot: .pinTap,
                    action: $settings.remotePinTapAction
                )
                remoteActionRow(
                    dotColor: .blue.opacity(0.65),
                    title: "Left Button (Blue) — Hold",
                    slot: .pinHold,
                    action: $settings.remotePinHoldAction
                )
                remoteActionRow(
                    dotColor: .gray,
                    title: "Right Button (Gray) — Tap",
                    slot: .cancelTap,
                    action: $settings.remoteCancelTapAction
                )
                remoteActionRow(
                    dotColor: .gray.opacity(0.65),
                    title: "Right Button (Gray) — Hold",
                    slot: .cancelHold,
                    action: $settings.remoteCancelHoldAction
                )

                HStack {
                    Text("During active remote dictation, tapping Right (Gray) always cancels recording safely.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                    Button("Reset All Defaults") {
                        stopCapturing()
                        settings.resetRemoteButtonActions()
                    }
                    .controlSize(.small)
                }
            }

            Section("AI Agent Speaker Hook (TTS → Remote Earphone)") {
                HStack {
                    Toggle("Enable Local Hook API (127.0.0.1)", isOn: $settings.hookServerEnabled)
                    Spacer()
                    Text(coordinator.hookServerRunning ? "● Port \(settings.hookServerPort)" : (coordinator.hookServerError ?? "Stopped"))
                        .font(.caption.monospaced())
                        .foregroundColor(coordinator.hookServerRunning ? .green : .secondary)
                }

                Picker("TTS Engine", selection: $settings.hookTTSEngine) {
                    ForEach(RemoteTTSEngine.allCases) { eng in
                        Text(eng.displayName).tag(eng)
                    }
                }

                if settings.hookTTSEngine == .macOSSay {
                    Picker("macOS Voice", selection: $settings.hookTTSVoice) {
                        ForEach(voices) { voice in
                            Text(voice.label).tag(voice.id)
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Speech Speed")
                            Spacer()
                            Text("\(settings.hookTTSRate) wpm")
                                .monospacedDigit()
                                .foregroundColor(.secondary)
                        }
                        Slider(
                            value: Binding(
                                get: { Double(settings.hookTTSRate) },
                                set: { settings.hookTTSRate = Int($0.rounded()) }
                            ),
                            in: 120...280,
                            step: 5
                        )
                    }
                } else {
                    Picker("Gemini Voice", selection: $settings.hookGeminiVoice) {
                        ForEach(GeminiVoicePreset.all) { preset in
                            Text(preset.label).tag(preset.id)
                        }
                    }

                    if settings.hookTTSEngine == .geminiLiveStream {
                        let liveModels = coordinator.geminiNativeAudioModels.isEmpty
                            ? [ACPModelInfo(modelId: settings.hookGeminiLiveAudioModelId, name: settings.hookGeminiLiveAudioModelId)]
                            : coordinator.geminiNativeAudioModels
                        Picker("Gemini Live Audio Model", selection: $settings.hookGeminiLiveAudioModelId) {
                            ForEach(liveModels) { m in
                                Text(m.name).tag(m.modelId)
                            }
                        }
                    } else {
                        let ttsModels = coordinator.geminiTTSModels.isEmpty
                            ? [ACPModelInfo(modelId: settings.hookGeminiTTSModelId, name: settings.hookGeminiTTSModelId)]
                            : coordinator.geminiTTSModels
                        Picker("Gemini TTS Model", selection: $settings.hookGeminiTTSModelId) {
                            ForEach(ttsModels) { m in
                                Text(m.name).tag(m.modelId)
                            }
                        }
                    }

                    Text(coordinator.hasGeminiAPIKey
                         ? "Uses your Gemini API key (Keychain). Auto-falls back to macOS say if offline."
                         : "Add Gemini API key in Setup & Engine to unlock natural Gemini voices (currently falling back to macOS say).")
                        .font(.caption)
                        .foregroundColor(coordinator.hasGeminiAPIKey ? .secondary : .orange)
                }

                Toggle("Fallback to Mac speaker when Remote is disconnected", isOn: $settings.hookFallbackToMacSpeaker)

                HStack(spacing: 6) {
                    TextField("Test message to speak…", text: $testSpeakText)
                        .textFieldStyle(.roundedBorder)
                    Button("Speak") {
                        Task {
                            _ = await coordinator.speakToRemote(RemoteSpeakRequest(text: testSpeakText))
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(testSpeakText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    Button("Stop") {
                        coordinator.stopRemoteSpeech()
                    }
                    .controlSize(.small)
                }

                HStack(spacing: 8) {
                    Button("Copy curl Command") {
                        let cmd = """
                        curl -s -X POST http://127.0.0.1:\(settings.hookServerPort)/speak \\
                          -H 'Content-Type: application/json' \\
                          -d '{"text":"Kerjaan udah selesai, semua test hijau."}'
                        """
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(cmd, forType: .string)
                        copiedHint = "Copied curl!"
                    }
                    .controlSize(.small)

                    Button("Copy Agent Hook Command") {
                        let cmd = "agvoice-speak --from-hook"
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(cmd, forType: .string)
                        copiedHint = "Copied hook CLI!"
                    }
                    .controlSize(.small)

                    if let copiedHint {
                        Text(copiedHint)
                            .font(.caption)
                            .foregroundColor(.green)
                    }
                    Spacer()
                }

                Text("Endpoints: POST /speak (JSON or text), POST /chime, POST /stop, GET /status, GET /debug on 127.0.0.1:\(settings.hookServerPort)")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("Live Remote & VAD Debugger") {
                if let dbg = liveDebug {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Pin Box: \(dbg.conversationState)")
                                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            Spacer()
                            Text("VAD: \(dbg.vad.speaking ? "SPEAKING" : (dbg.vad.calibrating ? "CALIBRATING" : (dbg.vad.running ? "IDLE" : "OFF")))")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundColor(dbg.vad.speaking ? .red : (dbg.vad.running ? .green : .secondary))
                        }
                        HStack {
                            Text(String(format: "Mic: %.1f dB | Floor: %.1f dB", dbg.vad.running ? dbg.vad.avgDb : dbg.bleLastAvgDb, dbg.vad.noiseFloorDb))
                                .font(.system(size: 11, design: .monospaced))
                            Spacer()
                            Text(String(format: "Trig ≥ %.1f | Stop < %.1f", dbg.vad.speechThreshDb, dbg.vad.releaseThreshDb))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(.secondary)
                        }
                        HStack {
                            Text("BLE Frames: \(dbg.bleAudioFrames) (age: \(dbg.bleLastFrameMsAgo >= 0 ? "\(dbg.bleLastFrameMsAgo)ms" : "none"))")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(.secondary)
                            Spacer()
                            Text("RemoteMic: \(dbg.conversationUsingRemoteMic ? "YES" : "NO") · Stream: \(dbg.bleMicStreaming ? "ON" : "OFF")")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(.secondary)
                        }
                        if dbg.vad.speaking {
                            Text(String(format: "Speech: %.1fs | Silence timer: %.2fs / %.1fs", dbg.vad.speechElapsedS, dbg.vad.silenceElapsedS, settings.conversationSilenceSeconds))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(.orange)
                        }
                        Text("Last Event: \(dbg.lastButtonEvent) · CLI: agvoice-debug")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                } else {
                    Text("Loading live telemetry…")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            DispatchQueue.global(qos: .userInitiated).async {
                let loaded = RemoteSpeechSynthesizer.curatedVoices()
                DispatchQueue.main.async {
                    voices = loaded
                }
            }
            liveDebug = coordinator.currentHookDebugSnapshot()
            debugTimer?.invalidate()
            debugTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { _ in
                Task { @MainActor in
                    liveDebug = coordinator.currentHookDebugSnapshot()
                }
            }
        }
        .onDisappear {
            debugTimer?.invalidate()
            debugTimer = nil
            stopCapturing()
        }
    }

    private var telemetrySummaryLine: String {
        var parts: [String] = []
        if let telem = coordinator.bleRemoteTelemetry {
            if telem.hasBatterySensor {
                let volts = Double(telem.batteryMillivolts) / 1000.0
                parts.append(String(format: "Battery %d%% (%.2fV)", telem.batteryPercent, volts))
            } else {
                parts.append("Battery \(telem.batteryPercent)%")
            }
            parts.append(String(format: "Gain %.1fx", telem.micGain))
            parts.append("NR \(telem.noiseReduction.shortName)")
            parts.append("Vol \(telem.speakerVolume)%")
            parts.append("PTT \(telem.pttMode.apiName)")
        } else if let batt = coordinator.bleRemoteBattery {
            parts.append("Connected · Battery \(batt)%")
        } else {
            parts.append("Connected via Bluetooth LE")
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func remoteActionRow(
        dotColor: Color,
        title: String,
        slot: RemoteCaptureSlot,
        action: Binding<RemoteButtonAction>
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Circle().fill(dotColor).frame(width: 9, height: 9)
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                Spacer()
                Picker("", selection: Binding<RemoteButtonAction.Kind>(
                    get: { action.wrappedValue.kind },
                    set: { newKind in
                        stopCapturing()
                        action.wrappedValue = RemoteButtonAction.defaultFor(
                            kind: newKind,
                            existingShortcut: action.wrappedValue.shortcut
                        )
                    }
                )) {
                    ForEach(RemoteButtonAction.Kind.allCases) { kind in
                        Text(kind.displayName).tag(kind)
                    }
                }
                .labelsHidden()
                .frame(width: 225)
            }

            if case .keyboardShortcut(let currentShortcut) = action.wrappedValue {
                HStack(spacing: 6) {
                    Spacer().frame(width: 15)
                    Button(capturingSlot == slot ? "Press any key/combo… (Esc cancels)" : "Key: \(currentShortcut.displayString)") {
                        if capturingSlot == slot {
                            stopCapturing()
                        } else {
                            startCapturing(slot: slot, binding: action)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(capturingSlot == slot ? .orange : .accentColor)
                    .controlSize(.small)

                    presetChip("↩", shortcut: RemoteButtonAction.presetReturn, binding: action)
                    presetChip("⌘↩", shortcut: RemoteButtonAction.presetCmdReturn, binding: action)
                    presetChip("→", shortcut: RemoteButtonAction.presetRightArrow, binding: action)
                    presetChip("←", shortcut: RemoteButtonAction.presetLeftArrow, binding: action)
                    presetChip("Space", shortcut: RemoteButtonAction.presetSpace, binding: action)
                }
            }
        }
    }

    @ViewBuilder
    private func presetChip(_ label: String, shortcut: HotkeyShortcut, binding: Binding<RemoteButtonAction>) -> some View {
        Button(label) {
            stopCapturing()
            binding.wrappedValue = .keyboardShortcut(shortcut)
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
        .disabled(binding.wrappedValue == .keyboardShortcut(shortcut))
    }

    private func startCapturing(slot: RemoteCaptureSlot, binding: Binding<RemoteButtonAction>) {
        stopCapturing()
        capturingSlot = slot
        coordinator.hotkeyMonitor.isSuspended = true

        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { event in
            if event.keyCode == 53 && event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
                stopCapturing()
                return nil
            }
            var cgFlags: CGEventFlags = []
            if event.modifierFlags.contains(.command) { cgFlags.insert(.maskCommand) }
            if event.modifierFlags.contains(.option) { cgFlags.insert(.maskAlternate) }
            if event.modifierFlags.contains(.control) { cgFlags.insert(.maskControl) }
            if event.modifierFlags.contains(.shift) { cgFlags.insert(.maskShift) }

            let captured = HotkeyShortcut(keyCode: event.keyCode, modifiers: cgFlags, isSoloModifier: false)
            binding.wrappedValue = .keyboardShortcut(captured)
            stopCapturing()
            return nil
        }
    }

    private func stopCapturing() {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
        capturingSlot = nil
        coordinator.hotkeyMonitor.isSuspended = false
    }
}

private struct TranscriptionSettingsTab: View {
    @ObservedObject var coordinator: DictationCoordinator
    @ObservedObject var settings: AppSettings

    private var acpModelList: [ACPModelInfo] {
        if !coordinator.availableModels.isEmpty { return coordinator.availableModels }
        return [
            ACPModelInfo(modelId: "gemini-4-hydrogen-low", name: "Gemini 4 Hydrogen (Low)"),
            ACPModelInfo(modelId: "gemini-4-carbon-low", name: "Gemini 4 Carbon (Low)"),
            ACPModelInfo(modelId: "gemini-4-neon-low", name: "Gemini 4 Neon (Low)")
        ]
    }

    private var liveModelList: [ACPModelInfo] {
        if !coordinator.geminiLiveModels.isEmpty { return coordinator.geminiLiveModels }
        return [
            ACPModelInfo(modelId: settings.geminiLiveModelId, name: settings.geminiLiveModelId)
        ]
    }

    private var cleanupModelList: [ACPModelInfo] {
        if !coordinator.geminiCleanupModels.isEmpty { return coordinator.geminiCleanupModels }
        return [
            ACPModelInfo(modelId: settings.geminiCleanupModelId, name: settings.geminiCleanupModelId)
        ]
    }

    var body: some View {
        Form {
            Section("Engine & Mode") {
                Picker("Speech Engine", selection: $settings.engine) {
                    ForEach(TranscriptionEngine.allCases) { eng in
                        Text(eng.displayName).tag(eng)
                    }
                }
                Text(settings.engine.summary)
                    .font(.caption)
                    .foregroundColor(.secondary)

                Picker("Default Mode", selection: $settings.mode) {
                    ForEach(TranscriptionMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                Text(settings.mode.summary)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("Model") {
                if settings.engine == .antigravityACP {
                    Picker("Antigravity Model", selection: $settings.modelId) {
                        ForEach(acpModelList) { model in
                            Text(model.name).tag(model.modelId)
                        }
                    }
                    Text("Models with (Low) effort give the fastest ~3s dictation latency using your Antigravity subscription.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    Picker("Gemini Live Model", selection: $settings.geminiLiveModelId) {
                        ForEach(liveModelList) { model in
                            Text(model.name).tag(model.modelId)
                        }
                    }
                    Picker("Clean-up Model (Smart / Formal)", selection: $settings.geminiCleanupModelId) {
                        ForEach(cleanupModelList) { model in
                            Text(model.name).tag(model.modelId)
                        }
                    }
                    Text("Live model streams real-time text to the HUD; Clean-up model polishes fillers/punctuation in ~0.5s after you stop.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Section("Custom Vocabulary (Optional)") {
                TextEditor(text: $settings.customVocabulary)
                    .font(.system(size: 12))
                    .frame(height: 70)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                    )
                Text("Comma-separated names, product terms, or acronyms (e.g. Antigravity, AGVoice, Kubernetes, Figma).")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

private struct PermissionsSettingsTab: View {
    @ObservedObject var coordinator: DictationCoordinator
    @ObservedObject var settings: AppSettings
    @State private var apiKeyInput: String = ""

    var body: some View {
        Form {
            Section("macOS Permissions") {
                permissionRow(
                    title: "Microphone",
                    detail: coordinator.micStatus.isGranted ? "Granted" : "Required to record your voice",
                    granted: coordinator.micStatus.isGranted,
                    actionTitle: coordinator.micStatus == .notDetermined ? "Request" : "Open Settings"
                ) {
                    if coordinator.micStatus == .notDetermined {
                        coordinator.requestMicrophonePermission()
                    } else {
                        coordinator.permissions.openMicrophoneSettings()
                    }
                }

                permissionRow(
                    title: "Accessibility",
                    detail: coordinator.accessibilityGranted ? "Granted" : "Required for global shortcut & auto-paste",
                    granted: coordinator.accessibilityGranted,
                    actionTitle: "Grant / Settings"
                ) {
                    coordinator.requestAccessibilityPermission()
                    coordinator.permissions.openAccessibilitySettings()
                }
            }

            Section("Gemini Live API Key (Real-Time Streaming · macOS Keychain)") {
                HStack {
                    Image(systemName: coordinator.hasGeminiAPIKey ? "checkmark.circle.fill" : "key.fill")
                        .foregroundColor(coordinator.hasGeminiAPIKey ? .green : .secondary)
                    Text(coordinator.geminiKeyStatus)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                    Spacer()
                }

                SecureField("Paste Gemini API Key (AIza…)", text: $apiKeyInput)
                    .textFieldStyle(.roundedBorder)

                HStack {
                    Button(coordinator.isTestingGeminiKey ? "Testing…" : "Save & Test Key") {
                        Task {
                            await coordinator.saveGeminiAPIKey(apiKeyInput)
                            if coordinator.hasGeminiAPIKey {
                                settings.engine = .geminiLive
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || coordinator.isTestingGeminiKey)

                    if coordinator.hasGeminiAPIKey {
                        Button("Clear Key") {
                            apiKeyInput = ""
                            Task { await coordinator.saveGeminiAPIKey("") }
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }

            Section("Antigravity CLI Engine (agy acp · Ultra Subscription)") {
                HStack {
                    Image(systemName: coordinator.agyAuth?.isSignedIn == true ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundColor(coordinator.agyAuth?.isSignedIn == true ? .green : .orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(coordinator.engineStatus.label)
                            .font(.system(size: 12, weight: .semibold))
                        if let details = coordinator.agyAuth?.details {
                            Text(details)
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .lineLimit(2)
                        }
                    }
                    Spacer()
                }

                TextField("Custom agy path (optional, auto-detected if blank)", text: $settings.agyExecutablePath)
                    .textFieldStyle(.roundedBorder)

                HStack {
                    Button("Re-check Status") {
                        coordinator.refreshPermissions()
                        Task { await coordinator.checkAgyAndWarmUp() }
                    }
                    Button("Restart Engine") {
                        coordinator.restartEngine()
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            coordinator.refreshPermissions()
            if apiKeyInput.isEmpty {
                apiKeyInput = KeychainHelper.loadGeminiAPIKey()
            }
        }
    }

    @ViewBuilder
    private func permissionRow(
        title: String,
        detail: String,
        granted: Bool,
        actionTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        HStack {
            Image(systemName: granted ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundColor(granted ? .green : .orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .medium))
                Text(detail).font(.caption).foregroundColor(.secondary)
            }
            Spacer()
            if !granted {
                Button(actionTitle, action: action)
                    .buttonStyle(.bordered)
            }
        }
    }
}
