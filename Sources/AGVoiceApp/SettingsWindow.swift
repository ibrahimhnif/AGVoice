import AGVoiceCore
import AppKit
import SwiftUI

public enum SettingsTab: Hashable {
    case general
    case transcription
    case skydive
    case permissions
}

@MainActor
public final class SettingsWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let coordinator: DictationCoordinator
    private let skydive: SkydiveCoordinator
    private let tabState = SettingsTabState()

    public init(coordinator: DictationCoordinator, skydive: SkydiveCoordinator) {
        self.coordinator = coordinator
        self.skydive = skydive
        super.init()
    }

    public func show(tab: SettingsTab = .general) {
        tabState.selectedTab = tab
        coordinator.refreshPermissions()
        skydive.refreshPermissions()

        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let rootView = SettingsRootView(coordinator: coordinator, skydive: skydive, tabState: tabState)
        let hosting = NSHostingView(rootView: rootView)

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 640),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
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
    @ObservedObject var skydive: SkydiveCoordinator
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

            TranscriptionSettingsTab(
                coordinator: coordinator,
                settings: coordinator.settings
            )
            .tabItem {
                Label("Transcription", systemImage: "waveform")
            }
            .tag(SettingsTab.transcription)

            SkydiveSettingsTab(
                coordinator: coordinator,
                skydive: skydive,
                settings: coordinator.settings
            )
            .tabItem {
                Label("Skydive", systemImage: "sparkles.tv")
            }
            .tag(SettingsTab.skydive)

            PermissionsSettingsTab(coordinator: coordinator, skydive: skydive, settings: coordinator.settings)
                .tabItem {
                    Label("Setup & Engine", systemImage: "checkmark.shield")
                }
                .tag(SettingsTab.permissions)
        }
        .padding(16)
        .frame(width: 580, height: 650)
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

private struct SkydiveSettingsTab: View {
    @ObservedObject var coordinator: DictationCoordinator
    @ObservedObject var skydive: SkydiveCoordinator
    @ObservedObject var settings: AppSettings

    private var conversationalModels: [ACPModelInfo] {
        let filtered = coordinator.geminiLiveModels.filter { !GeminiLiveProtocol.isTranscribeLiveModel($0.modelId) }
        if filtered.isEmpty {
            return [
                ACPModelInfo(modelId: "gemini-live-1", name: "Gemini Live 1 (GA · Best for Tools & Lowest Cost)"),
                ACPModelInfo(modelId: "gemini-4-live", name: "Gemini 4 Live (BidiGenerateContent)")
            ]
        }
        if !filtered.contains(where: { $0.modelId == settings.skydiveModelId }) {
            return [ACPModelInfo(modelId: settings.skydiveModelId, name: settings.skydiveModelId)] + filtered
        }
        return filtered
    }

    var body: some View {
        Form {
            Section("Skydive Live Screen + Voice Collaborator") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(skydive.isActive ? "Session Active (\(skydive.costStats.formattedBadge))" : "Ready (0 tokens while idle)")
                            .font(.system(size: 13, weight: .semibold))
                        Text("On-demand JPEG screenshots + sliding-window compression + auto-sleep save ~85-95% tokens vs continuous video.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Button(skydive.isActive ? "Stop Skydive" : "Start Skydive") {
                        skydive.toggleSession(discoveredLiveModels: coordinator.geminiLiveModels)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(skydive.isActive ? .red : .accentColor)
                }
            }

            Section("Control Mode") {
                Picker("Mode", selection: $settings.skydiveMode) {
                    ForEach(SkydiveMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.radioGroup)

                Text(settings.skydiveMode.summary)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("Gemini Live Voice & Model") {
                Picker("Native-Audio Live Model", selection: $settings.skydiveModelId) {
                    ForEach(conversationalModels) { model in
                        Text(model.name).tag(model.modelId)
                    }
                }

                Picker("Assistant Voice", selection: $settings.skydiveVoiceName) {
                    ForEach(SkydiveProtocol.availableVoices, id: \.self) { voice in
                        Text(voice).tag(voice)
                    }
                }
            }

            Section("Cost Guardrails & Safety") {
                Toggle("Auto-send current screen when I speak (0 FPS idle)", isOn: $settings.skydiveAutoSnapshotOnSpeech)
                Text("Otomatis kirim 1 screenshot segar (~Rp 5) tiap lo mulai bicara / ganti app dan sesudah setiap aksi Agent, tanpa streaming video saat diam.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Toggle("Speaker Echo Guard (Auto-gate mic while AI speaks)", isOn: $settings.skydiveSpeakerEchoGuard)
                Text("Wajib ON kalau pakai speaker + mic terpisah (anti-echo & hemat token). Matikan hanya jika pakai headset dan mau potong suara langsung. macOS Hardware Echo Cancellation (AEC) selalu aktif otomatis.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Auto-Sleep on Idle (Rp 0 while sleeping)")
                        Spacer()
                        Text("\(Int(settings.skydiveIdleSleepSeconds))s")
                            .monospacedDigit()
                            .foregroundColor(.secondary)
                    }
                    Slider(value: $settings.skydiveIdleSleepSeconds, in: 15...60, step: 5)
                }

                Picker("On-Demand Screenshot Resolution", selection: $settings.skydiveMaxImageDimension) {
                    Text("768 px (Cheapest)").tag(768)
                    Text("1024 px (Balanced)").tag(1024)
                    Text("1280 px (Sharpest)").tag(1280)
                }

                Stepper("Max Interactive Agent Steps: \(settings.skydiveMaxToolSteps)", value: $settings.skydiveMaxToolSteps, in: 2...12)

                Picker("Autopilot Smart Vision Check Interval", selection: $settings.skydiveAutopilotFrameInterval) {
                    Text("Every 1.5s (Fastest)").tag(1.5)
                    Text("Every 2.0s (Balanced · Recommended)").tag(2.0)
                    Text("Every 3.0s (Extra Cheap)").tag(3.0)
                    Text("Every 5.0s (Ultra Cheap)").tag(5.0)
                }

                Stepper("Max Autopilot Multi-Step Chain: \(settings.skydiveAutopilotMaxSteps)", value: $settings.skydiveAutopilotMaxSteps, in: 6...25)

                Text("In Autopilot mode, static frames are automatically skipped (16×16 perceptual diff) so tokens are only used on real screen steps. Press Esc anywhere to stop instantly.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

private struct PermissionsSettingsTab: View {
    @ObservedObject var coordinator: DictationCoordinator
    @ObservedObject var skydive: SkydiveCoordinator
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

                permissionRow(
                    title: "Screen Recording (Skydive)",
                    detail: skydive.screenRecordingGranted ? "Granted" : "Optional — needed only for Skydive on-demand screen vision",
                    granted: skydive.screenRecordingGranted,
                    actionTitle: "Grant / Settings"
                ) {
                    coordinator.permissions.requestScreenRecordingAccess()
                    coordinator.permissions.openScreenRecordingSettings()
                    skydive.refreshPermissions()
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

                    if coordinator.needsKeychainUnlock {
                        Button("Unlock Keychain") {
                            Task {
                                await coordinator.loadGeminiAPIKeyFromKeychain(allowUI: true)
                                apiKeyInput = KeychainHelper.loadGeminiAPIKey(allowUI: false)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    }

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
                        skydive.refreshPermissions()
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
            skydive.refreshPermissions()
            if apiKeyInput.isEmpty {
                apiKeyInput = KeychainHelper.loadGeminiAPIKey(allowUI: false)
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
