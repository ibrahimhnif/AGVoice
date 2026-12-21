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
    @Published public private(set) var needsKeychainUnlock: Bool = false
    @Published public private(set) var geminiKeyStatus: String = "Checking Keychain…"
    @Published public private(set) var isTestingGeminiKey: Bool = false
    @Published public private(set) var history: [HistoryItem] = []
    @Published public private(set) var micStatus: MicrophonePermissionStatus = .notDetermined
    @Published public private(set) var accessibilityGranted: Bool = false
    @Published public private(set) var agyAuth: AgyAuthStatus?

    // MARK: Hands-Free Conversation Mode State
    @Published public private(set) var conversationState: ConversationStateMachine.State = .inactive
    @Published public private(set) var pinnedTargetName: String? = nil
    @Published public private(set) var conversationLevels: [Float] = Array(repeating: 0.08, count: 14)
    @Published public private(set) var conversationSpeechElapsed: TimeInterval = 0
    @Published public private(set) var conversationLiveText: String = ""

    public var onOpenPermissionsRequested: (() -> Void)?

    private let acpClient: AgyACPClient
    private let geminiLiveClient: GeminiLiveClient
    private let audioRecorder: AudioRecorder
    private let liveAudioStreamer: LiveAudioStreamer
    private let vadMonitor: VADAudioMonitor
    private let pinnedTargetManager: PinnedTargetManager
    private let conversationEvaluator: ConversationEvaluator
    private let textInjector: TextInjector
    private let soundFeedback: SoundFeedback

    private var conversationSM: ConversationStateMachine
    private var pinnedTarget: PinnedTarget?
    private var pendingConversationSegment: VADRecordedSegment?
    private var conversationEvalTask: Task<Void, Never>?
    private var countdownTimer: Timer?
    private nonisolated let conversationLiveSinkBox = LockedAudioSink()
    private var conversationLiveForwardTask: Task<Void, Error>?
    private var conversationLiveSessionActive = false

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
        self.vadMonitor = VADAudioMonitor()
        self.vadMonitor.silencePauseSeconds = settings.conversationSilenceSeconds
        self.pinnedTargetManager = PinnedTargetManager()
        self.conversationEvaluator = ConversationEvaluator()
        self.conversationSM = ConversationStateMachine(countdownDurationSeconds: settings.conversationCountdownSeconds)
        self.hotkeyMonitor = HotkeyMonitor(
            shortcut: settings.shortcut,
            conversationShortcut: settings.conversationShortcut,
            allowDoubleTapConversation: settings.allowDoubleTapConversation,
            holdThresholdSeconds: settings.holdThresholdSeconds
        )
        self.textInjector = TextInjector()
        self.soundFeedback = SoundFeedback()

        bindCallbacks()
        observeSettings()

        // Non-blocking Keychain load so an ad-hoc rebuild never freezes Menu Bar startup.
        Task { [weak self] in
            await self?.loadGeminiAPIKeyFromKeychain(allowUI: false)
        }
    }

    public func loadGeminiAPIKeyFromKeychain(allowUI: Bool) async {
        let outcome = await Task.detached(priority: .userInitiated) {
            KeychainHelper.loadGeminiAPIKeyDetailed(allowUI: allowUI)
        }.value

        switch outcome {
        case .found:
            self.hasGeminiAPIKey = true
            self.needsKeychainUnlock = false
            self.geminiKeyStatus = "API key saved in Keychain"
            await testGeminiAPIKey()
        case .interactionRequired:
            self.hasGeminiAPIKey = false
            self.needsKeychainUnlock = true
            self.geminiKeyStatus = "Keychain locked after update — click Unlock Keychain or re-paste key"
        case .notFound:
            self.hasGeminiAPIKey = false
            self.needsKeychainUnlock = false
            self.geminiKeyStatus = "Not configured"
        }
    }

    public var isRecording: Bool {
        audioRecorder.isRecording || liveAudioStreamer.isRunning
    }

    public var isConversationActive: Bool {
        conversationSM.isActive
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
        stopCountdownTimer()
        conversationEvalTask?.cancel()
        cancelConversationLiveStream()
        vadMonitor.stop()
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
        needsKeychainUnlock = false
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

    // MARK: - Hands-Free Conversation Mode (Pinned Target + Smart Auto-Enter)

    public func toggleConversationMode() {
        // Silently discard any brief single-shot recording started during Tap #1 of double-tap
        if isRecording {
            cancelRecordingSilently()
        }

        if conversationSM.isActive {
            stopConversationMode()
        } else {
            startConversationMode()
        }
    }

    public func startConversationMode() {
        let status = permissions.microphoneStatus()
        self.micStatus = status
        if status == .notDetermined {
            Task {
                let granted = await permissions.requestMicrophoneAccess()
                refreshPermissions()
                if granted {
                    startConversationMode()
                } else {
                    showTransientHUD(.error(message: "Microphone permission denied"), duration: 2.4)
                    onOpenPermissionsRequested?()
                }
            }
            return
        }
        guard status == .authorized else {
            soundFeedback.play(.error, enabled: settings.soundFeedbackEnabled)
            showTransientHUD(.error(message: "Enable Microphone in Settings"), duration: 2.5)
            onOpenPermissionsRequested?()
            return
        }

        if settings.engine == .geminiLive && !hasGeminiAPIKey {
            soundFeedback.play(.error, enabled: settings.soundFeedbackEnabled)
            showTransientHUD(.error(message: "Add Gemini API key in Settings"), duration: 2.5)
            onOpenPermissionsRequested?()
            return
        }

        guard let target = pinnedTargetManager.captureCurrentTarget() else {
            soundFeedback.play(.error, enabled: settings.soundFeedbackEnabled)
            showTransientHUD(.error(message: "Click a textbox first to pin Live Chat"), duration: 2.4)
            return
        }

        pinnedTarget = target
        pinnedTargetName = target.appName
        conversationSM.countdownDurationSeconds = settings.conversationCountdownSeconds
        vadMonitor.silencePauseSeconds = settings.conversationSilenceSeconds

        let effect = conversationSM.handle(.startSession)
        syncConversationState()
        applyConversationEffect(effect)

        soundFeedback.play(.startRecording, enabled: settings.soundFeedbackEnabled)
        hudDismissTask?.cancel()
        hudPhase = .hidden
    }

    public func stopConversationMode() {
        stopCountdownTimer()
        conversationEvalTask?.cancel()
        conversationEvalTask = nil
        cancelConversationLiveStream()
        pendingConversationSegment = nil
        pinnedTarget = nil
        pinnedTargetName = nil
        conversationLiveText = ""

        let effect = conversationSM.handle(.stopSession)
        syncConversationState()
        applyConversationEffect(effect)

        soundFeedback.play(.cancel, enabled: settings.soundFeedbackEnabled)
        showTransientHUD(.success(message: "Live Chat stopped"), duration: 1.0)
    }

    public func pauseConversation() {
        stopCountdownTimer()
        conversationEvalTask?.cancel()
        cancelConversationLiveStream()
        conversationLiveText = ""
        let effect = conversationSM.handle(.pause)
        syncConversationState()
        applyConversationEffect(effect)
    }

    public func resumeConversation() {
        let effect = conversationSM.handle(.resume)
        syncConversationState()
        applyConversationEffect(effect)
    }

    public func repinConversationTarget() {
        guard let target = pinnedTargetManager.captureCurrentTarget() else {
            showTransientHUD(.error(message: "Focus target app first, then Re-pin"), duration: 2.0)
            return
        }
        pinnedTarget = target
        pinnedTargetName = target.appName
        if case .targetLost = conversationSM.state {
            let effect = conversationSM.handle(.targetRepinned)
            syncConversationState()
            applyConversationEffect(effect)
        }
        showTransientHUD(.success(message: "Pinned: \(target.appName)"), duration: 1.2)
    }

    public func sendConversationDraftNow() {
        stopCountdownTimer()
        let effect = conversationSM.handle(.sendNow)
        syncConversationState()
        applyConversationEffect(effect)
    }

    public func holdConversationCountdown() {
        stopCountdownTimer()
        let effect = conversationSM.handle(.holdDraft)
        syncConversationState()
        applyConversationEffect(effect)
    }

    public func clearConversationDraft() {
        stopCountdownTimer()
        cancelConversationLiveStream()
        conversationLiveText = ""
        vadMonitor.discardActiveSpeech()
        let effect = conversationSM.handle(.clearDraft)
        syncConversationState()
        applyConversationEffect(effect)
        soundFeedback.play(.cancel, enabled: settings.soundFeedbackEnabled)
    }

    private func startConversationLiveStreamIfEligible(localStream: AsyncStream<Data>) {
        guard settings.engine == .geminiLive else {
            conversationLiveSinkBox.finishAndClear()
            return
        }
        let apiKey = KeychainHelper.loadGeminiAPIKey()
        guard !apiKey.isEmpty else {
            conversationLiveSinkBox.finishAndClear()
            return
        }

        let liveModel = settings.geminiLiveModelId
        let capturedMode = settings.mode
        let capturedVocab = settings.customVocabulary

        conversationLiveText = ""
        conversationLiveSessionActive = true
        conversationLiveForwardTask?.cancel()
        conversationLiveForwardTask = Task { [weak self] in
            guard let self else { return }
            let remoteSink = try await self.geminiLiveClient.beginStreamingSession(
                apiKey: apiKey,
                modelId: liveModel,
                mode: capturedMode,
                customVocabulary: capturedVocab
            ) { [weak self] text in
                Task { @MainActor in
                    guard let self, self.conversationSM.isActive else { return }
                    self.conversationLiveText = text
                }
            }
            for await chunk in localStream {
                remoteSink.yield(chunk)
            }
        }
    }

    private func cancelConversationLiveStream() {
        conversationLiveSinkBox.finishAndClear()
        conversationLiveForwardTask?.cancel()
        conversationLiveForwardTask = nil
        if conversationLiveSessionActive {
            conversationLiveSessionActive = false
            Task { await geminiLiveClient.cancelSession() }
        }
    }

    private func syncConversationState() {
        conversationState = conversationSM.state
        if case .countdown = conversationSM.state {
            startCountdownTimer()
        } else {
            stopCountdownTimer()
        }
    }

    private func applyConversationEffect(_ effect: ConversationStateMachine.Effect) {
        switch effect {
        case .none:
            break

        case .startVAD:
            do {
                vadMonitor.silencePauseSeconds = settings.conversationSilenceSeconds
                try vadMonitor.start()
            } catch {
                soundFeedback.play(.error, enabled: settings.soundFeedbackEnabled)
                showTransientHUD(.error(message: error.localizedDescription), duration: 2.5)
                stopConversationMode()
            }

        case .stopVAD:
            vadMonitor.stop()

        case .evaluateSegment(let existingDraft):
            guard let segment = pendingConversationSegment else {
                let next = conversationSM.handle(.evaluationFailed)
                syncConversationState()
                applyConversationEffect(next)
                return
            }
            pendingConversationSegment = nil
            runConversationEvaluation(segment: segment, existingDraft: existingDraft)

        case .injectText(let text):
            runConversationInjection(text: text)
        }
    }

    private func runConversationEvaluation(segment: VADRecordedSegment, existingDraft: String) {
        conversationEvalTask?.cancel()

        let engine = settings.engine
        let mode = settings.mode
        let vocab = settings.customVocabulary
        let acpModel = settings.modelId
        let geminiModel = settings.geminiCleanupModelId
        let apiKey = KeychainHelper.loadGeminiAPIKey()

        // Close the live PCM stream (if active) so every last chunk flushes before finalizing
        conversationLiveSinkBox.finishAndClear()
        let forwardTask = conversationLiveForwardTask
        conversationLiveForwardTask = nil
        let hadLiveSession = conversationLiveSessionActive
        conversationLiveSessionActive = false

        conversationEvalTask = Task { [weak self] in
            guard let self else { return }
            defer { self.conversationLiveText = "" }
            do {
                let result: ConversationEvaluationResult
                switch engine {
                case .antigravityACP:
                    result = try await self.conversationEvaluator.evaluateWithACP(
                        client: self.acpClient,
                        wavData: segment.wavData,
                        existingDraft: existingDraft,
                        mode: mode,
                        modelId: acpModel,
                        customVocabulary: vocab
                    )
                    self.engineStatus = await self.acpClient.status

                case .geminiLive:
                    var liveTranscript = ""
                    if hadLiveSession {
                        if let forwardTask {
                            try? await forwardTask.value
                        }
                        if let finalized = try? await self.geminiLiveClient.finishSession(
                            mode: mode == .formal ? .smartCleanup : mode,
                            cleanupModelId: geminiModel,
                            customVocabulary: vocab,
                            apiKey: apiKey
                        ) {
                            liveTranscript = finalized.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    }

                    if !liveTranscript.isEmpty {
                        // Fast text-only decision (~0.3-0.5s) on the live transcript already displayed in HUD!
                        let decided = try await self.conversationEvaluator.decideOnLiveTranscript(
                            newTranscript: liveTranscript,
                            existingDraft: existingDraft,
                            mode: mode,
                            modelId: geminiModel,
                            customVocabulary: vocab,
                            apiKey: apiKey
                        )
                        result = decided.result
                        if decided.resolvedModelId != self.settings.geminiCleanupModelId {
                            self.settings.geminiCleanupModelId = decided.resolvedModelId
                        }
                    } else {
                        // Fallback to direct WAV evaluation if live stream produced no text
                        let evaluated = try await self.conversationEvaluator.evaluateWithGeminiREST(
                            wavData: segment.wavData,
                            existingDraft: existingDraft,
                            mode: mode,
                            modelId: geminiModel,
                            customVocabulary: vocab,
                            apiKey: apiKey
                        )
                        result = evaluated.result
                        if evaluated.resolvedModelId != self.settings.geminiCleanupModelId {
                            self.settings.geminiCleanupModelId = evaluated.resolvedModelId
                        }
                    }
                }

                guard !Task.isCancelled else { return }
                let eff = self.conversationSM.handle(.evaluationCompleted(result))
                self.syncConversationState()
                self.applyConversationEffect(eff)
            } catch {
                guard !Task.isCancelled else { return }
                let eff = self.conversationSM.handle(.evaluationFailed)
                self.syncConversationState()
                self.applyConversationEffect(eff)
                self.showTransientHUD(.error(message: error.localizedDescription), duration: 2.2)
            }
        }
    }

    private func runConversationInjection(text: String) {
        guard let target = pinnedTarget else {
            textInjector.copyToClipboard(text)
            let eff = conversationSM.handle(.injectionTargetLost(text: text))
            syncConversationState()
            applyConversationEffect(eff)
            return
        }

        let pressEnter = settings.conversationAutoEnter
        let restoreClipboard = settings.restoreClipboardEnabled
        let mode = settings.mode
        let modelId = settings.engine == .antigravityACP ? settings.modelId : settings.geminiCleanupModelId

        Task { [weak self] in
            guard let self else { return }
            let outcome = await self.pinnedTargetManager.quickBounceInject(
                text: text,
                into: target,
                pressEnter: pressEnter,
                restoreClipboard: restoreClipboard
            )

            let item = HistoryItem(
                text: text,
                mode: mode,
                modelId: modelId,
                durationSeconds: 0
            )
            self.history.insert(item, at: 0)
            if self.history.count > 5 {
                self.history.removeLast(self.history.count - 5)
            }

            switch outcome {
            case .sent:
                self.soundFeedback.play(.success, enabled: self.settings.soundFeedbackEnabled)
                let eff = self.conversationSM.handle(.injectionSucceeded)
                self.syncConversationState()
                self.applyConversationEffect(eff)
                self.showTransientHUD(.success(message: "Sent to \(target.appName)"), duration: 1.0)

            case .copiedOnly:
                self.soundFeedback.play(.success, enabled: self.settings.soundFeedbackEnabled)
                let eff = self.conversationSM.handle(.injectionSucceeded)
                self.syncConversationState()
                self.applyConversationEffect(eff)
                self.showTransientHUD(.success(message: "Copied (enable Accessibility)"), duration: 1.6)

            case .targetLostCopied:
                self.soundFeedback.play(.error, enabled: self.settings.soundFeedbackEnabled)
                let eff = self.conversationSM.handle(.injectionTargetLost(text: text))
                self.syncConversationState()
                self.applyConversationEffect(eff)
            }
        }
    }

    private func startCountdownTimer() {
        guard countdownTimer == nil else { return }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let typing = self.settings.conversationTypingGuard
                    && self.pinnedTargetManager.isUserActivelyTyping(within: 1.0)
                let eff = self.conversationSM.handle(.countdownTick(delta: 0.05, userActivelyTyping: typing))
                self.syncConversationState()
                self.applyConversationEffect(eff)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.countdownTimer = timer
    }

    private func stopCountdownTimer() {
        countdownTimer?.invalidate()
        countdownTimer = nil
    }

    // MARK: - Single-Shot Dictation (Right Control Push-to-Talk / Toggle)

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

        // If Hands-Free Conversation Mode is running, pause it cleanly for this manual single-shot dictation!
        if conversationSM.isActive {
            stopCountdownTimer()
            cancelConversationLiveStream()
            conversationLiveText = ""
            let eff = conversationSM.handle(.manualDictationStarted)
            syncConversationState()
            applyConversationEffect(eff)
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
            resumeConversationAfterManualIfNeeded()
            soundFeedback.play(.error, enabled: settings.soundFeedbackEnabled)
            showTransientHUD(.error(message: error.localizedDescription), duration: 2.5)
        }
    }

    private func startGeminiLiveRecording() {
        let apiKey = KeychainHelper.loadGeminiAPIKey()
        guard !apiKey.isEmpty else {
            hotkeyMonitor.resetState()
            resumeConversationAfterManualIfNeeded()
            soundFeedback.play(.error, enabled: settings.soundFeedbackEnabled)
            showTransientHUD(.error(message: "Add Gemini API key in Settings"), duration: 2.5)
            onOpenPermissionsRequested?()
            return
        }

        let liveModel = settings.geminiLiveModelId
        let capturedMode = settings.mode
        let capturedVocab = settings.customVocabulary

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

                for await chunk in localStream {
                    remoteSink.yield(chunk)
                }
            }
        } catch {
            liveAudioSinkBox.finishAndClear()
            hotkeyMonitor.resetState()
            resumeConversationAfterManualIfNeeded()
            soundFeedback.play(.error, enabled: settings.soundFeedbackEnabled)
            showTransientHUD(.error(message: error.localizedDescription), duration: 2.5)
        }
    }

    public func cancelRecording() {
        guard isRecording else { return }
        cancelRecordingSilently()
        resumeConversationAfterManualIfNeeded()
        soundFeedback.play(.cancel, enabled: settings.soundFeedbackEnabled)
    }

    private func cancelRecordingSilently() {
        audioRecorder.cancelRecording()
        liveAudioStreamer.cancel()
        liveAudioSinkBox.finishAndClear()
        liveSessionInitTask?.cancel()
        liveSessionInitTask = nil
        activeRecordingEngine = nil
        currentLiveText = ""
        hudPhase = .hidden
    }

    private func resumeConversationAfterManualIfNeeded() {
        if case .pausedByManual = conversationSM.state {
            let eff = conversationSM.handle(.manualDictationFinished)
            syncConversationState()
            applyConversationEffect(eff)
        }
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
            resumeConversationAfterManualIfNeeded()
            soundFeedback.play(.cancel, enabled: settings.soundFeedbackEnabled)
            showTransientHUD(.error(message: "No speech detected"), duration: 1.3)
            return
        } catch {
            resumeConversationAfterManualIfNeeded()
            soundFeedback.play(.error, enabled: settings.soundFeedbackEnabled)
            showTransientHUD(.error(message: error.localizedDescription), duration: 2.2)
            return
        }

        soundFeedback.play(.stopRecording, enabled: settings.soundFeedbackEnabled)
        isTranscribing = true
        hudPhase = .transcribing(mode: capturedMode)

        Task {
            defer {
                self.isTranscribing = false
                self.resumeConversationAfterManualIfNeeded()
            }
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

        let stats = liveAudioStreamer.stop()
        liveAudioSinkBox.finishAndClear()

        if stats.durationSeconds < AudioRecorder.minimumDurationSeconds
            || stats.peakDecibels < AudioRecorder.minimumPeakDecibels {
            forwardTask?.cancel()
            Task { await geminiLiveClient.cancelSession() }
            resumeConversationAfterManualIfNeeded()
            soundFeedback.play(.cancel, enabled: settings.soundFeedbackEnabled)
            showTransientHUD(.error(message: "No speech detected"), duration: 1.3)
            return
        }

        soundFeedback.play(.stopRecording, enabled: settings.soundFeedbackEnabled)
        isTranscribing = true
        hudPhase = .transcribing(mode: capturedMode)

        Task {
            defer {
                self.isTranscribing = false
                self.resumeConversationAfterManualIfNeeded()
            }
            do {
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
            case .toggleConversationMode:
                self.toggleConversationMode()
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

        let convSinkBox = conversationLiveSinkBox
        vadMonitor.onSpeechStarted = { [weak self] in
            // Prepare FIFO stream synchronously BEFORE pre-roll PCM chunks are yielded by VAD!
            let (localStream, localContinuation) = AsyncStream<Data>.makeStream()
            convSinkBox.set(localContinuation)

            DispatchQueue.main.async {
                guard let self else {
                    convSinkBox.finishAndClear()
                    return
                }
                let eff = self.conversationSM.handle(.speechDetected)
                self.syncConversationState()
                self.applyConversationEffect(eff)
                self.startConversationLiveStreamIfEligible(localStream: localStream)
            }
        }

        vadMonitor.onSpeakingPCMChunk = { pcmChunk in
            convSinkBox.yield(pcmChunk)
        }

        vadMonitor.onSegmentComplete = { [weak self] segment in
            guard let self else { return }
            self.pendingConversationSegment = segment
            let eff = self.conversationSM.handle(.silenceDetected)
            self.syncConversationState()
            self.applyConversationEffect(eff)
        }

        vadMonitor.onAudioLevel = { [weak self] level, isSpeaking, elapsed in
            guard let self, self.conversationSM.isActive else { return }
            self.conversationLevels.removeFirst()
            self.conversationLevels.append(max(0.08, level))
            if isSpeaking {
                self.conversationSpeechElapsed = elapsed
            }
        }
    }

    private func observeSettings() {
        settings.$shortcut
            .sink { [weak self] newShortcut in
                self?.hotkeyMonitor.shortcut = newShortcut
            }
            .store(in: &cancellables)

        settings.$conversationShortcut
            .sink { [weak self] newConvShortcut in
                self?.hotkeyMonitor.conversationShortcut = newConvShortcut
            }
            .store(in: &cancellables)

        settings.$allowDoubleTapConversation
            .sink { [weak self] allow in
                self?.hotkeyMonitor.allowDoubleTapConversation = allow
            }
            .store(in: &cancellables)

        settings.$holdThresholdSeconds
            .sink { [weak self] newThreshold in
                self?.hotkeyMonitor.holdThresholdSeconds = newThreshold
            }
            .store(in: &cancellables)

        settings.$conversationSilenceSeconds
            .sink { [weak self] newSilence in
                self?.vadMonitor.silencePauseSeconds = newSilence
            }
            .store(in: &cancellables)

        settings.$conversationCountdownSeconds
            .sink { [weak self] newCountdown in
                self?.conversationSM.countdownDurationSeconds = newCountdown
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
