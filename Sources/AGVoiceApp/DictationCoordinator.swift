import AGVoiceCore
import Combine
import Foundation

public enum HUDPhase: Equatable {
    case hidden
    case recording(mode: TranscriptionMode, elapsed: TimeInterval, levels: [Float], liveText: String)
    case transcribing(mode: TranscriptionMode)
    case success(message: String)
    case error(message: String)

    public var isVisible: Bool {
        if case .hidden = self { return false }
        return true
    }

    public var hasLiveText: Bool {
        if case .recording(_, _, _, let text) = self {
            return !text.isEmpty
        }
        return false
    }
}

private final class LockedAudioSink: @unchecked Sendable {
    private let lock = NSLock()
    private var sink: AsyncStream<Data>.Continuation?

    func set(_ newSink: AsyncStream<Data>.Continuation?) {
        lock.lock()
        sink = newSink
        lock.unlock()
    }

    func yield(_ data: Data) {
        lock.lock()
        let current = sink
        lock.unlock()
        current?.yield(data)
    }

    func finishAndClear() {
        lock.lock()
        let current = sink
        sink = nil
        lock.unlock()
        current?.finish()
    }
}

@MainActor
public final class DictationCoordinator: ObservableObject {
    public let settings: AppSettings
    public let permissions: PermissionsManager
    public let hotkeyMonitor: HotkeyMonitor

    @Published public private(set) var hudPhase: HUDPhase = .hidden
    @Published public private(set) var engineStatus: AgyEngineStatus = .stopped
    @Published public private(set) var availableModels: [ACPModelInfo] = []
    @Published public private(set) var geminiLiveModels: [ACPModelInfo] = []
    @Published public private(set) var geminiCleanupModels: [ACPModelInfo] = []
    @Published public private(set) var hasGeminiAPIKey: Bool = false
    @Published public private(set) var geminiKeyStatus: String = "Not configured"
    @Published public private(set) var isTestingGeminiKey: Bool = false
    @Published public private(set) var history: [HistoryItem] = []
    @Published public private(set) var micStatus: MicrophonePermissionStatus = .notDetermined
    @Published public private(set) var accessibilityGranted: Bool = false
    @Published public private(set) var agyAuth: AgyAuthStatus?

    public var onOpenPermissionsRequested: (() -> Void)?

    private let acpClient: AgyACPClient
    private let geminiLiveClient: GeminiLiveClient
    private let audioRecorder: AudioRecorder
    private let liveAudioStreamer: LiveAudioStreamer
    private let textInjector: TextInjector
    private let soundFeedback: SoundFeedback

    private var cancellables: Set<AnyCancellable> = []
    private var hudDismissTask: Task<Void, Never>?
    private var accessibilityPollTimer: Timer?
    private var levelBars: [Float] = Array(repeating: 0.08, count: 14)
    private var isTranscribing = false

    private var activeRecordingEngine: TranscriptionEngine?
    private var currentLiveText: String = ""
    private var currentElapsed: TimeInterval = 0
    private nonisolated let liveAudioSinkBox = LockedAudioSink()
    private var liveSessionInitTask: Task<Void, Error>?

    public init(settings: AppSettings = AppSettings()) {
        self.settings = settings
        self.permissions = PermissionsManager()
        self.acpClient = AgyACPClient(customExecutablePath: settings.agyExecutablePath)
        self.geminiLiveClient = GeminiLiveClient()
        self.audioRecorder = AudioRecorder()
        self.liveAudioStreamer = LiveAudioStreamer()
        self.hotkeyMonitor = HotkeyMonitor(
            shortcut: settings.shortcut,
            holdThresholdSeconds: settings.holdThresholdSeconds
        )
        self.textInjector = TextInjector()
        self.soundFeedback = SoundFeedback()

        let existingKey = KeychainHelper.loadGeminiAPIKey()
        self.hasGeminiAPIKey = !existingKey.isEmpty
        self.geminiKeyStatus = existingKey.isEmpty ? "Not configured" : "API key saved in Keychain"

        bindCallbacks()
        observeSettings()
    }

    public var isRecording: Bool {
        audioRecorder.isRecording || liveAudioStreamer.isRunning
    }

    public var needsSetup: Bool {
        if !micStatus.isGranted || !accessibilityGranted {
            return true
        }
        switch settings.engine {
        case .antigravityACP:
            return agyAuth?.isSignedIn == false
        case .geminiLive:
            return !hasGeminiAPIKey
        }
    }

    public var activeEngineReady: Bool {
        switch settings.engine {
        case .antigravityACP:
            if case .ready = engineStatus { return true }
            return false
        case .geminiLive:
            return hasGeminiAPIKey
        }
    }

    public func start() {
        refreshPermissions()
        if accessibilityGranted {
            hotkeyMonitor.start()
        } else {
            startAccessibilityPolling()
        }

        Task {
            if settings.engine == .antigravityACP {
                await checkAgyAndWarmUp()
            } else {
                // Still check agy auth lightly in background; validate Gemini key & discover models if saved.
                let auth = await permissions.checkAgyStatus(customPath: settings.agyExecutablePath)
                self.agyAuth = auth
                if hasGeminiAPIKey {
                    await testGeminiAPIKey()
                }
            }
        }
    }

    public func shutdown() {
        accessibilityPollTimer?.invalidate()
        accessibilityPollTimer = nil
        hotkeyMonitor.stop()
        audioRecorder.cancelRecording()
        liveAudioStreamer.cancel()
        liveAudioSinkBox.finishAndClear()
        liveSessionInitTask?.cancel()
        liveSessionInitTask = nil
        Task {
            await acpClient.shutdown()
            await geminiLiveClient.cancelSession()
        }
    }

    public func refreshPermissions() {
        micStatus = permissions.microphoneStatus()
        accessibilityGranted = permissions.isAccessibilityGranted()
        if accessibilityGranted && !hotkeyMonitor.isRunning {
            hotkeyMonitor.start()
            accessibilityPollTimer?.invalidate()
            accessibilityPollTimer = nil
        }
    }

    public func requestMicrophonePermission() {
        Task {
            _ = await permissions.requestMicrophoneAccess()
            refreshPermissions()
        }
    }

    public func requestAccessibilityPermission() {
        _ = permissions.promptForAccessibility()
        refreshPermissions()
        if !accessibilityGranted {
            startAccessibilityPolling()
        }
    }

    public func saveGeminiAPIKey(_ key: String) async {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        KeychainHelper.saveGeminiAPIKey(trimmed)
        hasGeminiAPIKey = !trimmed.isEmpty
        if trimmed.isEmpty {
            geminiLiveModels = []
            geminiCleanupModels = []
            geminiKeyStatus = "API key cleared"
            return
        }
        await testGeminiAPIKey()
    }

    public func testGeminiAPIKey() async {
        let key = KeychainHelper.loadGeminiAPIKey()
        guard !key.isEmpty else {
            hasGeminiAPIKey = false
            geminiKeyStatus = "Not configured"
            return
        }

        isTestingGeminiKey = true
        geminiKeyStatus = "Verifying API key & discovering models…"
        defer { isTestingGeminiKey = false }

        do {
            let discovered = try await geminiLiveClient.discoverModels(apiKey: key)
            self.hasGeminiAPIKey = true
            self.geminiLiveModels = discovered.liveModels
            self.geminiCleanupModels = discovered.cleanupModels

            if !discovered.liveModels.isEmpty,
               !discovered.liveModels.contains(where: { $0.modelId == settings.geminiLiveModelId }) {
                settings.geminiLiveModelId = discovered.liveModels[0].modelId
            }
            if !discovered.cleanupModels.isEmpty,
               !discovered.cleanupModels.contains(where: { $0.modelId == settings.geminiCleanupModelId }) {
                settings.geminiCleanupModelId = discovered.cleanupModels[0].modelId
            }

            if discovered.liveModels.isEmpty {
                geminiKeyStatus = "Key valid, but no bidiGenerateContent Live models returned"
            } else {
                geminiKeyStatus = "Connected · \(discovered.liveModels.count) Live model(s) ready"
            }
        } catch {
            geminiKeyStatus = "Error: \(error.localizedDescription)"
        }
    }

    public func checkAgyAndWarmUp() async {
        engineStatus = .starting
        await acpClient.updateExecutablePath(settings.agyExecutablePath)
        let auth = await permissions.checkAgyStatus(customPath: settings.agyExecutablePath)
        self.agyAuth = auth

        guard auth.executablePath != nil, auth.isSignedIn else {
            engineStatus = .error(auth.details)
            return
        }

        do {
            try await acpClient.warmUp()
            let models = await acpClient.availableModels
            if !models.isEmpty {
                self.availableModels = models
            }
            self.engineStatus = await acpClient.status
        } catch {
            self.engineStatus = .error(error.localizedDescription)
        }
    }

    public func restartEngine() {
        if settings.engine == .geminiLive {
            Task { await testGeminiAPIKey() }
            return
        }
        Task {
            engineStatus = .starting
            await acpClient.updateExecutablePath(settings.agyExecutablePath)
            do {
                try await acpClient.restart()
                let models = await acpClient.availableModels
                if !models.isEmpty {
                    self.availableModels = models
                }
                self.engineStatus = await acpClient.status
            } catch {
                self.engineStatus = .error(error.localizedDescription)
            }
        }
    }

    public func toggleManualRecording() {
        if isRecording {
            hotkeyMonitor.resetState()
            stopAndTranscribe()
        } else {
            startRecording()
        }
    }

    public func copyHistoryItem(_ item: HistoryItem) {
        textInjector.copyToClipboard(item.text)
        showTransientHUD(.success(message: "Copied from history"), duration: 1.2)
    }

    public func startRecording() {
        guard !isTranscribing, !isRecording else { return }

        let status = permissions.microphoneStatus()
        self.micStatus = status
        if status == .notDetermined {
            Task {
                let granted = await permissions.requestMicrophoneAccess()
                refreshPermissions()
                if granted {
                    startRecording()
                } else {
                    hotkeyMonitor.resetState()
                    showTransientHUD(.error(message: "Microphone permission denied"), duration: 2.4)
                    onOpenPermissionsRequested?()
                }
            }
            return
        }

        guard status == .authorized else {
            hotkeyMonitor.resetState()
            soundFeedback.play(.error, enabled: settings.soundFeedbackEnabled)
            showTransientHUD(.error(message: "Enable Microphone in Settings"), duration: 2.5)
            onOpenPermissionsRequested?()
            return
        }

        hudDismissTask?.cancel()
        levelBars = Array(repeating: 0.08, count: 14)
        currentLiveText = ""
        currentElapsed = 0

        switch settings.engine {
        case .antigravityACP:
            startACPRecording()
        case .geminiLive:
            startGeminiLiveRecording()
        }
    }

    private func startACPRecording() {
        do {
            try audioRecorder.startRecording()
            activeRecordingEngine = .antigravityACP
            soundFeedback.play(.startRecording, enabled: settings.soundFeedbackEnabled)
            hudPhase = .recording(mode: settings.mode, elapsed: 0, levels: levelBars, liveText: "")
        } catch {
            hotkeyMonitor.resetState()
            soundFeedback.play(.error, enabled: settings.soundFeedbackEnabled)
            showTransientHUD(.error(message: error.localizedDescription), duration: 2.5)
        }
    }

    private func startGeminiLiveRecording() {
        let apiKey = KeychainHelper.loadGeminiAPIKey()
        guard !apiKey.isEmpty else {
            hotkeyMonitor.resetState()
            soundFeedback.play(.error, enabled: settings.soundFeedbackEnabled)
            showTransientHUD(.error(message: "Add Gemini API key in Settings"), duration: 2.5)
            onOpenPermissionsRequested?()
            return
        }

        let liveModel = settings.geminiLiveModelId
        let capturedMode = settings.mode
        let capturedVocab = settings.customVocabulary

        // Create a synchronous FIFO pre-buffer sink so audio capture can begin at t=0
        // and every PCM chunk flows strictly in order into the WebSocket session.
        let (localStream, localContinuation) = AsyncStream<Data>.makeStream()
        liveAudioSinkBox.set(localContinuation)

        do {
            try liveAudioStreamer.start()
            activeRecordingEngine = .geminiLive
            soundFeedback.play(.startRecording, enabled: settings.soundFeedbackEnabled)
            hudPhase = .recording(mode: capturedMode, elapsed: 0, levels: levelBars, liveText: "")

            liveSessionInitTask?.cancel()
            liveSessionInitTask = Task { [weak self] in
                guard let self else { return }
                let remoteSink = try await self.geminiLiveClient.beginStreamingSession(
                    apiKey: apiKey,
                    modelId: liveModel,
                    mode: capturedMode,
                    customVocabulary: capturedVocab
                ) { [weak self] text in
                    Task { @MainActor in
                        guard let self, self.activeRecordingEngine == .geminiLive, self.liveAudioStreamer.isRunning else { return }
                        self.currentLiveText = text
                        self.hudPhase = .recording(
                            mode: self.settings.mode,
                            elapsed: self.currentElapsed,
                            levels: self.levelBars,
                            liveText: text
                        )
                    }
                }

                // Forward every chunk strictly in FIFO order until localStream ends
                for await chunk in localStream {
                    remoteSink.yield(chunk)
                }
            }
        } catch {
            liveAudioSinkBox.finishAndClear()
            hotkeyMonitor.resetState()
            soundFeedback.play(.error, enabled: settings.soundFeedbackEnabled)
            showTransientHUD(.error(message: error.localizedDescription), duration: 2.5)
        }
    }

    public func cancelRecording() {
        guard isRecording else { return }
        audioRecorder.cancelRecording()
        liveAudioStreamer.cancel()
        liveAudioSinkBox.finishAndClear()
        liveSessionInitTask?.cancel()
        liveSessionInitTask = nil
        activeRecordingEngine = nil
        currentLiveText = ""
        Task {
            await geminiLiveClient.cancelSession()
        }
        soundFeedback.play(.cancel, enabled: settings.soundFeedbackEnabled)
        hudPhase = .hidden
    }

    public func stopAndTranscribe() {
        guard isRecording else { return }
        let engine = activeRecordingEngine ?? settings.engine
        activeRecordingEngine = nil

        switch engine {
        case .antigravityACP:
            stopAndTranscribeACP()
        case .geminiLive:
            stopAndTranscribeGeminiLive()
        }
    }

    private func stopAndTranscribeACP() {
        let capturedMode = settings.mode
        let capturedModel = settings.modelId
        let capturedVocab = settings.customVocabulary

        let recorded: RecordedAudio
        do {
            recorded = try audioRecorder.stopRecording()
        } catch AudioRecorderError.tooShortOrSilent {
            soundFeedback.play(.cancel, enabled: settings.soundFeedbackEnabled)
            showTransientHUD(.error(message: "No speech detected"), duration: 1.3)
            return
        } catch {
            soundFeedback.play(.error, enabled: settings.soundFeedbackEnabled)
            showTransientHUD(.error(message: error.localizedDescription), duration: 2.2)
            return
        }

        soundFeedback.play(.stopRecording, enabled: settings.soundFeedbackEnabled)
        isTranscribing = true
        hudPhase = .transcribing(mode: capturedMode)

        Task {
            defer { self.isTranscribing = false }
            do {
                let text = try await acpClient.transcribe(
                    audioData: recorded.data,
                    mimeType: recorded.mimeType,
                    mode: capturedMode,
                    modelId: capturedModel,
                    customVocabulary: capturedVocab
                )

                self.engineStatus = await acpClient.status
                let models = await acpClient.availableModels
                if !models.isEmpty {
                    self.availableModels = models
                }

                self.deliverTranscript(
                    text,
                    mode: capturedMode,
                    modelId: capturedModel,
                    duration: recorded.durationSeconds
                )
            } catch {
                self.engineStatus = await acpClient.status
                self.soundFeedback.play(.error, enabled: self.settings.soundFeedbackEnabled)
                self.showTransientHUD(.error(message: error.localizedDescription), duration: 2.8)
            }
        }
    }

    private func stopAndTranscribeGeminiLive() {
        let capturedMode = settings.mode
        let capturedLiveModel = settings.geminiLiveModelId
        let capturedCleanupModel = settings.geminiCleanupModelId
        let capturedVocab = settings.customVocabulary
        let apiKey = KeychainHelper.loadGeminiAPIKey()
        let forwardTask = liveSessionInitTask
        liveSessionInitTask = nil

        // 1. Stop mic and flush final PCM chunk synchronously into localStream
        let stats = liveAudioStreamer.stop()
        // 2. Finish localStream AFTER the last PCM chunk has been yielded!
        liveAudioSinkBox.finishAndClear()

        if stats.durationSeconds < AudioRecorder.minimumDurationSeconds
            || stats.peakDecibels < AudioRecorder.minimumPeakDecibels {
            forwardTask?.cancel()
            Task { await geminiLiveClient.cancelSession() }
            soundFeedback.play(.cancel, enabled: settings.soundFeedbackEnabled)
            showTransientHUD(.error(message: "No speech detected"), duration: 1.3)
            return
        }

        soundFeedback.play(.stopRecording, enabled: settings.soundFeedbackEnabled)
        isTranscribing = true
        hudPhase = .transcribing(mode: capturedMode)

        Task {
            defer { self.isTranscribing = false }
            do {
                // Wait until EVERY buffered PCM chunk has been forwarded to GeminiLiveClient's FIFO stream
                if let forwardTask {
                    try await forwardTask.value
                }

                let text = try await geminiLiveClient.finishSession(
                    mode: capturedMode,
                    cleanupModelId: capturedCleanupModel,
                    customVocabulary: capturedVocab,
                    apiKey: apiKey
                )

                self.deliverTranscript(
                    text,
                    mode: capturedMode,
                    modelId: capturedLiveModel,
                    duration: stats.durationSeconds
                )
            } catch {
                await geminiLiveClient.cancelSession()
                self.soundFeedback.play(.error, enabled: self.settings.soundFeedbackEnabled)
                self.showTransientHUD(.error(message: error.localizedDescription), duration: 3.0)
            }
        }
    }

    private func deliverTranscript(
        _ rawText: String,
        mode: TranscriptionMode,
        modelId: String,
        duration: TimeInterval
    ) {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            soundFeedback.play(.cancel, enabled: settings.soundFeedbackEnabled)
            showTransientHUD(.error(message: "No speech detected"), duration: 1.4)
            return
        }

        let item = HistoryItem(
            text: trimmed,
            mode: mode,
            modelId: modelId,
            durationSeconds: duration
        )
        history.insert(item, at: 0)
        if history.count > 5 {
            history.removeLast(history.count - 5)
        }

        let injection = textInjector.inject(
            text: trimmed,
            autoPaste: settings.autoPasteEnabled,
            restoreClipboard: settings.restoreClipboardEnabled
        )

        soundFeedback.play(.success, enabled: settings.soundFeedbackEnabled)
        switch injection {
        case .pasted:
            showTransientHUD(.success(message: "Pasted"), duration: 1.1)
        case .copiedOnly:
            showTransientHUD(.success(message: "Copied to clipboard"), duration: 1.6)
        }
    }

    private func bindCallbacks() {
        hotkeyMonitor.onAction = { [weak self] action in
            guard let self else { return }
            switch action {
            case .startRecording:
                self.startRecording()
            case .stopAndTranscribe:
                self.stopAndTranscribe()
            case .cancelRecording:
                self.cancelRecording()
            case .none:
                break
            }
        }

        audioRecorder.onAudioLevel = { [weak self] level, elapsed in
            guard let self, self.audioRecorder.isRecording else { return }
            self.currentElapsed = elapsed
            self.levelBars.removeFirst()
            self.levelBars.append(max(0.08, level))
            self.hudPhase = .recording(mode: self.settings.mode, elapsed: elapsed, levels: self.levelBars, liveText: "")
        }

        liveAudioStreamer.onAudioLevel = { [weak self] level, elapsed in
            guard let self, self.liveAudioStreamer.isRunning else { return }
            self.currentElapsed = elapsed
            self.levelBars.removeFirst()
            self.levelBars.append(max(0.08, level))
            self.hudPhase = .recording(
                mode: self.settings.mode,
                elapsed: elapsed,
                levels: self.levelBars,
                liveText: self.currentLiveText
            )
        }

        let sinkBox = liveAudioSinkBox
        liveAudioStreamer.onPCMChunk = { pcmChunk in
            sinkBox.yield(pcmChunk)
        }
    }

    private func observeSettings() {
        settings.$shortcut
            .sink { [weak self] newShortcut in
                self?.hotkeyMonitor.shortcut = newShortcut
            }
            .store(in: &cancellables)

        settings.$holdThresholdSeconds
            .sink { [weak self] newThreshold in
                self?.hotkeyMonitor.holdThresholdSeconds = newThreshold
            }
            .store(in: &cancellables)

        settings.$engine
            .dropFirst()
            .sink { [weak self] newEngine in
                guard let self else { return }
                Task { @MainActor in
                    switch newEngine {
                    case .antigravityACP:
                        if case .ready = self.engineStatus { return }
                        await self.checkAgyAndWarmUp()
                    case .geminiLive:
                        if self.hasGeminiAPIKey && self.geminiLiveModels.isEmpty {
                            await self.testGeminiAPIKey()
                        }
                    }
                }
            }
            .store(in: &cancellables)
    }

    private func showTransientHUD(_ phase: HUDPhase, duration: TimeInterval) {
        hudDismissTask?.cancel()
        hudPhase = phase
        hudDismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            guard !Task.isCancelled else { return }
            if self?.hudPhase == phase {
                self?.hudPhase = .hidden
            }
        }
    }

    private func startAccessibilityPolling() {
        accessibilityPollTimer?.invalidate()
        let timer = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshPermissions()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.accessibilityPollTimer = timer
    }
}
