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

private final class LockedBool: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set(_ newValue: Bool) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func get() -> Bool {
        lock.lock()
        let current = value
        lock.unlock()
        return current
    }
}

private final class LockedBLEFrameTelemetry: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: UInt64 = 0
    private var lastFrameAt: Date? = nil
    private var lastAvgDb: Float = -160.0

    func record(avgDb: Float) {
        lock.lock()
        frames &+= 1
        lastFrameAt = Date()
        lastAvgDb = avgDb
        lock.unlock()
    }

    func snapshot() -> (frames: UInt64, msAgo: Int, avgDb: Float) {
        lock.lock()
        let f = frames
        let ms = lastFrameAt.map { Int(max(0, Date().timeIntervalSince($0) * 1000.0)) } ?? -1
        let db = lastAvgDb
        lock.unlock()
        return (f, ms, db)
    }
}

private final class LockedRemoteAudioBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var pcm = Data()
    private var startedAt: Date?
    private var peakDecibels: Float = -160.0
    private var active = false
    private var lastLevelEmitTime: TimeInterval = 0

    func start() {
        lock.lock()
        pcm.removeAll(keepingCapacity: true)
        startedAt = Date()
        peakDecibels = -160.0
        active = true
        lastLevelEmitTime = 0
        lock.unlock()
    }

    func append(pcm16LE: Data, peakDb: Float) -> (elapsed: TimeInterval, emitLevel: Bool)? {
        lock.lock()
        defer { lock.unlock() }
        guard active else { return nil }
        pcm.append(pcm16LE)
        if peakDb > peakDecibels {
            peakDecibels = peakDb
        }
        let now = Date()
        let elapsed = startedAt.map { now.timeIntervalSince($0) } ?? 0
        let ref = now.timeIntervalSinceReferenceDate
        let shouldEmit = (ref - lastLevelEmitTime) >= 0.033
        if shouldEmit {
            lastLevelEmitTime = ref
        }
        return (elapsed, shouldEmit)
    }

    func finish() -> (pcm: Data, duration: TimeInterval, peakDb: Float) {
        lock.lock()
        let outPCM = pcm
        let dur = startedAt.map { Date().timeIntervalSince($0) } ?? 0
        let peak = peakDecibels
        pcm.removeAll(keepingCapacity: false)
        startedAt = nil
        peakDecibels = -160.0
        active = false
        lock.unlock()
        return (outPCM, dur, peak)
    }

    func cancel() {
        lock.lock()
        pcm.removeAll(keepingCapacity: false)
        startedAt = nil
        peakDecibels = -160.0
        active = false
        lock.unlock()
    }
}

@MainActor
public final class DictationCoordinator: ObservableObject {
    public let settings: AppSettings
    public let permissions: PermissionsManager
    public let hotkeyMonitor: HotkeyMonitor
    public let bleRemote: BLERemoteManager
    public let hookServer: RemoteHookServer

    @Published public private(set) var hudPhase: HUDPhase = .hidden
    @Published public private(set) var engineStatus: AgyEngineStatus = .stopped
    @Published public private(set) var availableModels: [ACPModelInfo] = []
    @Published public private(set) var geminiLiveModels: [ACPModelInfo] = []
    @Published public private(set) var geminiCleanupModels: [ACPModelInfo] = []
    @Published public private(set) var geminiNativeAudioModels: [ACPModelInfo] = []
    @Published public private(set) var geminiTTSModels: [ACPModelInfo] = []
    @Published public private(set) var hasGeminiAPIKey: Bool = false
    @Published public private(set) var geminiKeyStatus: String = "Not configured"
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

    // MARK: BLE Remote Hardware & Local Hook Server State
    @Published public private(set) var bleRemoteConnected: Bool = false
    @Published public private(set) var bleRemoteBattery: Int? = nil
    @Published public private(set) var bleRemoteStatus: String = "Off"
    @Published public private(set) var bleRemoteTelemetry: BLERemoteManager.DeviceTelemetry? = nil
    @Published public private(set) var isConversationUsingRemoteMic: Bool = false
    @Published public private(set) var hookServerRunning: Bool = false
    @Published public private(set) var hookServerError: String? = nil
    @Published public private(set) var isSpeakingTTS: Bool = false

    public var onOpenPermissionsRequested: (() -> Void)?

    private let acpClient: AgyACPClient
    private let geminiLiveClient: GeminiLiveClient
    private let geminiSpeechClient: GeminiSpeechClient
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
    private var isRemoteRecording = false
    private var currentLiveText: String = ""
    private var currentElapsed: TimeInterval = 0
    private nonisolated let liveAudioSinkBox = LockedAudioSink()
    private nonisolated let remoteAudioBuffer = LockedRemoteAudioBuffer()
    private nonisolated let bleFrameTelemetry = LockedBLEFrameTelemetry()
    private nonisolated let conversationUsingRemoteMicFlag = LockedBool()
    private var lastRemoteButtonEventDesc: String = "none"
    private var liveSessionInitTask: Task<Void, Error>?

    public init(settings: AppSettings = AppSettings()) {
        self.settings = settings
        self.permissions = PermissionsManager()
        self.bleRemote = BLERemoteManager()
        self.hookServer = RemoteHookServer()
        self.acpClient = AgyACPClient(customExecutablePath: settings.agyExecutablePath)
        self.geminiLiveClient = GeminiLiveClient()
        self.geminiSpeechClient = GeminiSpeechClient()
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

        let existingKey = KeychainHelper.loadGeminiAPIKey()
        self.hasGeminiAPIKey = !existingKey.isEmpty
        self.geminiKeyStatus = existingKey.isEmpty ? "Not configured" : "API key saved in Keychain"

        bindCallbacks()
        observeSettings()
    }

    public var isRecording: Bool {
        audioRecorder.isRecording || liveAudioStreamer.isRunning || isRemoteRecording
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

        if settings.bleRemoteEnabled {
            bleRemote.start()
        }

        if settings.hookServerEnabled {
            hookServer.start(port: settings.hookServerPort)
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
        conversationUsingRemoteMicFlag.set(false)
        isConversationUsingRemoteMic = false
        hotkeyMonitor.stop()
        hookServer.stop()
        bleRemote.stop()
        audioRecorder.cancelRecording()
        liveAudioStreamer.cancel()
        remoteAudioBuffer.cancel()
        isRemoteRecording = false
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
            self.geminiNativeAudioModels = discovered.nativeAudioModels
            self.geminiTTSModels = discovered.ttsModels

            if !discovered.liveModels.isEmpty,
               !discovered.liveModels.contains(where: { $0.modelId == settings.geminiLiveModelId }) {
                settings.geminiLiveModelId = discovered.liveModels[0].modelId
            }
            if !discovered.cleanupModels.isEmpty,
               !discovered.cleanupModels.contains(where: { $0.modelId == settings.geminiCleanupModelId }) {
                settings.geminiCleanupModelId = discovered.cleanupModels[0].modelId
            }
            if !discovered.nativeAudioModels.isEmpty,
               !discovered.nativeAudioModels.contains(where: { $0.modelId == settings.hookGeminiLiveAudioModelId }) {
                settings.hookGeminiLiveAudioModelId = discovered.nativeAudioModels[0].modelId
            }
            if !discovered.ttsModels.isEmpty,
               !discovered.ttsModels.contains(where: { $0.modelId == settings.hookGeminiTTSModelId }) {
                settings.hookGeminiTTSModelId = discovered.ttsModels[0].modelId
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
        let wantsRemoteOnly = (settings.conversationMicSource == .remoteBLE)
        let willUseRemoteMic = wantsRemoteOnly || (settings.conversationMicSource == .auto && bleRemote.isConnected)

        if wantsRemoteOnly && !bleRemote.isConnected {
            soundFeedback.play(.error, enabled: settings.soundFeedbackEnabled)
            showTransientHUD(.error(message: "Connect AGVoice Remote first (or set Live Chat Mic to Auto)"), duration: 2.6)
            return
        }

        if !willUseRemoteMic {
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
        if bleRemote.isConnected && !isRemoteRecording {
            if case .paused = conversationSM.state {
                bleRemote.setLED(.transcribing) // Amber LED = Live Chat Paused
            } else {
                bleRemote.setLED(conversationSM.isActive ? .liveChat : .connected)
            }
        }
    }

    private func applyConversationEffect(_ effect: ConversationStateMachine.Effect) {
        switch effect {
        case .none:
            break

        case .startVAD:
            let useRemoteMic: Bool
            switch settings.conversationMicSource {
            case .macMic:
                useRemoteMic = false
            case .remoteBLE:
                useRemoteMic = bleRemote.isConnected
            case .auto:
                useRemoteMic = bleRemote.isConnected
            }

            if settings.conversationMicSource == .remoteBLE && !bleRemote.isConnected {
                soundFeedback.play(.error, enabled: settings.soundFeedbackEnabled)
                showTransientHUD(.error(message: "AGVoice Remote disconnected"), duration: 2.2)
                stopConversationMode()
                return
            }

            vadMonitor.silencePauseSeconds = settings.conversationSilenceSeconds
            if useRemoteMic {
                isConversationUsingRemoteMic = true
                conversationUsingRemoteMicFlag.set(true)
                vadMonitor.startExternalInput()
                bleRemote.setMicStreaming(true)
                bleRemote.setLED(.liveChat)
            } else {
                isConversationUsingRemoteMic = false
                conversationUsingRemoteMicFlag.set(false)
                do {
                    try vadMonitor.start()
                } catch {
                    soundFeedback.play(.error, enabled: settings.soundFeedbackEnabled)
                    showTransientHUD(.error(message: error.localizedDescription), duration: 2.5)
                    stopConversationMode()
                }
            }

        case .stopVAD:
            vadMonitor.stop()
            if isConversationUsingRemoteMic {
                isConversationUsingRemoteMic = false
                conversationUsingRemoteMicFlag.set(false)
                if !isRemoteRecording && bleRemote.isConnected {
                    bleRemote.setMicStreaming(false)
                }
            }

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

    // MARK: - BLE Hardware Remote Dictation (INMP441 16 kHz IMA-ADPCM + 3 Buttons)

    public func testBLERemoteChime() {
        guard bleRemote.isConnected else { return }
        bleRemote.playChime(.sent)
    }

    public func reconnectBLERemote() {
        settings.bleRemoteEnabled = true
        bleRemote.reconnect()
    }

    public func syncBLERemoteConfig() {
        guard bleRemote.isConnected else { return }
        bleRemote.setPTTMode(settings.remotePTTMode)
        bleRemote.setMicGain(settings.remoteMicGain)
        bleRemote.setVolume(UInt8(clamping: settings.remoteSpeakerVolume))
        bleRemote.setHoldThresholdMs(settings.remoteHoldThresholdMs)
        bleRemote.setNoiseReduction(settings.remoteNoiseReduction)
        bleRemote.setLED(conversationSM.isActive ? .liveChat : .connected)
    }

    public func stopRemoteSpeech() {
        bleRemote.flushSpeaker()
        geminiSpeechClient.stopMacSpeakerPlayback()
        isSpeakingTTS = false
    }

    public func playRemoteChime(named name: String) -> Bool {
        guard bleRemote.isConnected else { return false }
        let chime: BLERemoteManager.Chime
        switch name.lowercased() {
        case "start": chime = .start
        case "stop": chime = .stop
        case "cancel": chime = .cancel
        case "error": chime = .error
        case "connected": chime = .connected
        default: chime = .sent
        }
        bleRemote.playChime(chime)
        return true
    }

    /// Synthesizes or streams spoken audio to AGVoice Remote's GY-PCM5102 speaker (or Mac fallback).
    /// Supports:
    ///  - Gemini Live Audio Stream (real-time WebSocket chunk-by-chunk -> BLE earphone in ~0.5s!)
    ///  - Gemini Native TTS REST (studio verbatim)
    ///  - macOS offline `say` (also used as automatic fallback when offline or without API key)
    public func speakToRemote(_ request: RemoteSpeakRequest) async -> RemoteSpeakOutcome {
        let text = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            return RemoteSpeakOutcome(ok: false, target: "skipped", chars: 0, error: "Empty text")
        }

        let requestedEngine = request.engine.flatMap(RemoteTTSEngine.fromAPIName) ?? settings.hookTTSEngine
        let apiKey = KeychainHelper.loadGeminiAPIKey()
        let effectiveEngine: RemoteTTSEngine = (requestedEngine != .macOSSay && apiKey.isEmpty) ? .macOSSay : requestedEngine

        let geminiVoice = (request.voice?.isEmpty == false) ? request.voice! : settings.hookGeminiVoice
        let macVoice = (request.voice?.isEmpty == false)
            ? request.voice
            : (settings.hookTTSVoice.isEmpty ? nil : settings.hookTTSVoice)
        let rate = request.rate ?? settings.hookTTSRate
        let playChime = request.chime ?? true
        let interrupt = request.interrupt ?? true
        let fallbackMac = request.fallbackMac ?? settings.hookFallbackToMacSpeaker
        let shouldWait = request.wait ?? false
        let liveAudioModel = settings.hookGeminiLiveAudioModelId
        let restTTSModel = settings.hookGeminiTTSModelId

        let remote = bleRemote
        let speechClient = geminiSpeechClient
        let isRemoteConnected = bleRemote.isConnected

        if isRemoteConnected {
            if playChime {
                bleRemote.playChime(.connected)
            }
            isSpeakingTTS = true
            let runRemote: @Sendable () async -> String? = {
                switch effectiveEngine {
                case .geminiLiveStream:
                    // Real-time streaming: pipe Gemini Live 24kHz -> 16kHz PCM chunks live into BLE as they arrive!
                    var streamHandle: BLERemoteManager.SpeakerStreamHandle? = nil
                    var streamDoneSem: DispatchSemaphore? = nil
                    do {
                        _ = try await speechClient.streamLiveSpeech(
                            apiKey: apiKey,
                            modelId: liveAudioModel,
                            voiceName: geminiVoice,
                            text: text
                        ) { chunk16k in
                            if streamHandle == nil {
                                let sem = DispatchSemaphore(value: 0)
                                streamDoneSem = sem
                                streamHandle = remote.beginSpeakerPCMStream(interruptExisting: interrupt) {
                                    sem.signal()
                                }
                            }
                            streamHandle?.append(chunk16k)
                        }
                        streamHandle?.finish()
                        if let sem = streamDoneSem {
                            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                                DispatchQueue.global(qos: .userInitiated).async {
                                    sem.wait()
                                    cont.resume()
                                }
                            }
                        }
                        return nil
                    } catch {
                        streamHandle?.abort()
                        // Graceful fallback to Gemini REST TTS, then macOS offline say
                        if let samples = try? await speechClient.synthesizeRESTSpeech(
                            apiKey: apiKey,
                            modelId: restTTSModel,
                            voiceName: geminiVoice,
                            text: text
                        ) {
                            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                                remote.streamSpeakerPCM16kHz(samples, interruptExisting: interrupt) { cont.resume() }
                            }
                            return nil
                        }
                        if let samples = try? await RemoteSpeechSynthesizer.synthesizePCM16kHz(
                            text: text, voice: macVoice, rate: rate
                        ) {
                            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                                remote.streamSpeakerPCM16kHz(samples, interruptExisting: interrupt) { cont.resume() }
                            }
                            return nil
                        }
                        return error.localizedDescription
                    }

                case .geminiTTS:
                    do {
                        let samples = try await speechClient.synthesizeRESTSpeech(
                            apiKey: apiKey,
                            modelId: restTTSModel,
                            voiceName: geminiVoice,
                            text: text
                        )
                        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                            remote.streamSpeakerPCM16kHz(samples, interruptExisting: interrupt) { cont.resume() }
                        }
                        return nil
                    } catch {
                        if let samples = try? await RemoteSpeechSynthesizer.synthesizePCM16kHz(
                            text: text, voice: macVoice, rate: rate
                        ) {
                            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                                remote.streamSpeakerPCM16kHz(samples, interruptExisting: interrupt) { cont.resume() }
                            }
                            return nil
                        }
                        return error.localizedDescription
                    }

                case .macOSSay:
                    do {
                        let samples = try await RemoteSpeechSynthesizer.synthesizePCM16kHz(
                            text: text, voice: macVoice, rate: rate
                        )
                        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                            remote.streamSpeakerPCM16kHz(samples, interruptExisting: interrupt) { cont.resume() }
                        }
                        return nil
                    } catch {
                        return error.localizedDescription
                    }
                }
            }

            if shouldWait {
                let err = await runRemote()
                isSpeakingTTS = false
                return RemoteSpeakOutcome(ok: err == nil, target: "remote:\(effectiveEngine.rawValue)", chars: text.count, error: err)
            } else {
                Task { [weak self] in
                    _ = await runRemote()
                    self?.isSpeakingTTS = false
                }
                return RemoteSpeakOutcome(ok: true, target: "remote:\(effectiveEngine.rawValue)", chars: text.count)
            }
        } else if fallbackMac {
            isSpeakingTTS = true
            let runMac: @Sendable () async -> String? = {
                if effectiveEngine == .geminiLiveStream {
                    if let samples = try? await speechClient.streamLiveSpeech(
                        apiKey: apiKey, modelId: liveAudioModel, voiceName: geminiVoice, text: text, onPCM16kHzChunk: { _ in }
                    ) {
                        await speechClient.playPCM16kHzOnMacSpeaker(samples)
                        return nil
                    }
                }
                if effectiveEngine == .geminiLiveStream || effectiveEngine == .geminiTTS {
                    if let samples = try? await speechClient.synthesizeRESTSpeech(
                        apiKey: apiKey, modelId: restTTSModel, voiceName: geminiVoice, text: text
                    ) {
                        await speechClient.playPCM16kHzOnMacSpeaker(samples)
                        return nil
                    }
                }
                do {
                    try await RemoteSpeechSynthesizer.speakOnMacSpeaker(text: text, voice: macVoice, rate: rate)
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }
            if shouldWait {
                let err = await runMac()
                isSpeakingTTS = false
                return RemoteSpeakOutcome(ok: err == nil, target: "mac_fallback", chars: text.count, error: err)
            } else {
                Task { [weak self] in
                    _ = await runMac()
                    self?.isSpeakingTTS = false
                }
                return RemoteSpeakOutcome(ok: true, target: "mac_fallback", chars: text.count)
            }
        } else {
            return RemoteSpeakOutcome(ok: true, target: "skipped", chars: text.count)
        }
    }

    public func currentHookStatusSnapshot() -> RemoteHookStatusSnapshot {
        RemoteHookStatusSnapshot(
            ok: true,
            remoteConnected: bleRemoteConnected,
            device: bleRemote.deviceName,
            battery: bleRemoteBattery,
            micGain: bleRemoteTelemetry?.micGain ?? settings.remoteMicGain,
            speakerVolume: bleRemoteTelemetry?.speakerVolume ?? settings.remoteSpeakerVolume,
            pttMode: (bleRemoteTelemetry?.pttMode ?? settings.remotePTTMode).apiName,
            port: settings.hookServerPort
        )
    }

    public func currentHookDebugSnapshot() -> RemoteHookDebugSnapshot {
        let bleStats = bleFrameTelemetry.snapshot()
        let vadSnap = vadMonitor.debugSnapshot()
        let stateLabel: String
        switch conversationState {
        case .inactive: stateLabel = "inactive"
        case .listeningIdle: stateLabel = "listeningIdle"
        case .speaking: stateLabel = "speaking"
        case .evaluating: stateLabel = "evaluating"
        case .buffering: stateLabel = "buffering"
        case .countdown(_, let rem, _): stateLabel = String(format: "countdown(%.1fs)", rem)
        case .injecting: stateLabel = "injecting"
        case .paused: stateLabel = "paused"
        case .pausedByManual: stateLabel = "pausedByManual"
        case .targetLost: stateLabel = "targetLost"
        }
        return RemoteHookDebugSnapshot(
            ok: true,
            remoteConnected: bleRemoteConnected,
            bleMicStreaming: bleRemote.isStreamingMic,
            bleAudioFrames: bleStats.frames,
            bleLastFrameMsAgo: bleStats.msAgo,
            bleLastAvgDb: bleStats.avgDb,
            lastButtonEvent: lastRemoteButtonEventDesc,
            conversationState: stateLabel,
            conversationMicSource: settings.conversationMicSource.rawValue,
            conversationUsingRemoteMic: isConversationUsingRemoteMic,
            isRemoteRecording: isRemoteRecording,
            micGain: bleRemoteTelemetry?.micGain ?? settings.remoteMicGain,
            noiseReduction: (bleRemoteTelemetry?.noiseReduction ?? settings.remoteNoiseReduction).shortName,
            speakerVolume: bleRemoteTelemetry?.speakerVolume ?? settings.remoteSpeakerVolume,
            pttMode: (bleRemoteTelemetry?.pttMode ?? settings.remotePTTMode).apiName,
            telemMicRMS: Int(bleRemoteTelemetry?.micRMS ?? 0),
            vad: vadSnap
        )
    }

    private func handleBLERemoteEvent(_ event: BLERemoteManager.ControlEvent) {
        lastRemoteButtonEventDesc = "\(event.button):\(event.type) (\(event.durationMs)ms)"
        switch event.type {
        case .micStreamStarted:
            // Only start single-shot PTT dictation if triggered by physical PTT button (or not owned by Live Chat VAD)
            if event.button == .ptt || !isConversationUsingRemoteMic {
                startRemoteRecording()
            }

        case .micStreamStopped:
            if isRemoteRecording {
                stopAndTranscribeRemote()
            }

        case .buttonUpTap:
            switch event.button {
            case .pin:
                executeRemoteButtonAction(settings.remotePinTapAction)
            case .cancel:
                // If actively recording from remote, always prioritize cancelling the active recording cleanly
                if isRecording {
                    cancelRecording()
                } else {
                    executeRemoteButtonAction(settings.remoteCancelTapAction)
                }
            default:
                break
            }

        case .buttonHoldTick:
            switch event.button {
            case .pin:
                executeRemoteButtonAction(settings.remotePinHoldAction)
            case .cancel:
                executeRemoteButtonAction(settings.remoteCancelHoldAction)
            default:
                break
            }

        case .buttonDown, .buttonUpHold:
            break
        }
    }

    private func executeRemoteButtonAction(_ action: RemoteButtonAction) {
        switch action {
        case .toggleLiveChat:
            toggleConversationMode()
        case .toggleLiveChatPause:
            if isRecording {
                cancelRecording()
            } else if conversationSM.isActive {
                if case .paused = conversationSM.state {
                    resumeConversation()
                    if bleRemote.isConnected { bleRemote.playChime(.start) }
                    showTransientHUD(.success(message: "Live Chat resumed"), duration: 1.0)
                } else {
                    pauseConversation()
                    if bleRemote.isConnected { bleRemote.playChime(.stop) }
                    showTransientHUD(.success(message: "Live Chat paused"), duration: 1.0)
                }
            }
        case .repinTarget:
            repinConversationTarget()
        case .cancelOrClear:
            if isRecording {
                cancelRecording()
            } else if conversationSM.isActive {
                clearConversationDraft()
            }
        case .cycleMode:
            cycleTranscriptionModeFromRemote()
        case .sendDraftNow:
            if conversationSM.isActive {
                sendConversationDraftNow()
            } else {
                _ = textInjector.sendShortcut(RemoteButtonAction.presetReturn)
            }
        case .keyboardShortcut(let shortcut):
            if textInjector.sendShortcut(shortcut) {
                showTransientHUD(.success(message: "Pressed \(shortcut.displayString)"), duration: 0.9)
            } else {
                soundFeedback.play(.error, enabled: settings.soundFeedbackEnabled)
                showTransientHUD(.error(message: "Enable Accessibility for shortcuts"), duration: 2.0)
            }
        case .none:
            break
        }
    }

    private func cycleTranscriptionModeFromRemote() {
        let all = TranscriptionMode.allCases
        guard let idx = all.firstIndex(of: settings.mode) else { return }
        let next = all[(idx + 1) % all.count]
        settings.mode = next
        showTransientHUD(.success(message: "Mode: \(next.displayName)"), duration: 1.3)
    }

    private func startRemoteRecording() {
        guard !isTranscribing, !isRecording else { return }

        if settings.engine == .geminiLive && !hasGeminiAPIKey {
            bleRemote.playChime(.error)
            bleRemote.setLED(.error)
            bleRemote.setMicStreaming(false)
            soundFeedback.play(.error, enabled: settings.soundFeedbackEnabled)
            showTransientHUD(.error(message: "Add Gemini API key in Settings"), duration: 2.5)
            onOpenPermissionsRequested?()
            return
        }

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
        isRemoteRecording = true
        remoteAudioBuffer.start()

        let capturedMode = settings.mode
        hudPhase = .recording(mode: capturedMode, elapsed: 0, levels: levelBars, liveText: "")

        switch settings.engine {
        case .antigravityACP:
            activeRecordingEngine = .antigravityACP

        case .geminiLive:
            activeRecordingEngine = .geminiLive
            let apiKey = KeychainHelper.loadGeminiAPIKey()
            let liveModel = settings.geminiLiveModelId
            let capturedVocab = settings.customVocabulary

            let (localStream, localContinuation) = AsyncStream<Data>.makeStream()
            liveAudioSinkBox.set(localContinuation)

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
                        guard let self, self.activeRecordingEngine == .geminiLive, self.isRemoteRecording else { return }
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
        }
    }

    private func stopAndTranscribeRemote() {
        guard isRemoteRecording else { return }
        isRemoteRecording = false

        let engine = activeRecordingEngine ?? settings.engine
        activeRecordingEngine = nil
        let captured = remoteAudioBuffer.finish()
        liveAudioSinkBox.finishAndClear()

        let capturedMode = settings.mode
        let capturedVocab = settings.customVocabulary
        let forwardTask = liveSessionInitTask
        liveSessionInitTask = nil

        if captured.duration < AudioRecorder.minimumDurationSeconds
            || captured.peakDb < AudioRecorder.minimumPeakDecibels
            || captured.pcm.isEmpty {
            forwardTask?.cancel()
            if engine == .geminiLive {
                Task { await geminiLiveClient.cancelSession() }
            }
            resumeConversationAfterManualIfNeeded()
            bleRemote.setLED(conversationSM.isActive ? .liveChat : .connected)
            soundFeedback.play(.cancel, enabled: settings.soundFeedbackEnabled)
            showTransientHUD(.error(message: "No speech detected"), duration: 1.3)
            return
        }

        isTranscribing = true
        hudPhase = .transcribing(mode: capturedMode)
        bleRemote.setLED(.transcribing)

        switch engine {
        case .antigravityACP:
            let capturedModel = settings.modelId
            let wavData = VADAudioMonitor.makeWAVData(pcm16Mono: captured.pcm, sampleRate: 16_000)
            Task {
                defer {
                    self.isTranscribing = false
                    self.resumeConversationAfterManualIfNeeded()
                }
                do {
                    let text = try await acpClient.transcribe(
                        audioData: wavData,
                        mimeType: "audio/wav",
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
                        duration: captured.duration
                    )
                } catch {
                    self.engineStatus = await acpClient.status
                    self.bleRemote.playChime(.error)
                    self.bleRemote.setLED(self.conversationSM.isActive ? .liveChat : .connected)
                    self.soundFeedback.play(.error, enabled: self.settings.soundFeedbackEnabled)
                    self.showTransientHUD(.error(message: error.localizedDescription), duration: 2.8)
                }
            }

        case .geminiLive:
            let capturedLiveModel = settings.geminiLiveModelId
            let capturedCleanupModel = settings.geminiCleanupModelId
            let apiKey = KeychainHelper.loadGeminiAPIKey()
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
                        duration: captured.duration
                    )
                } catch {
                    await geminiLiveClient.cancelSession()
                    self.bleRemote.playChime(.error)
                    self.bleRemote.setLED(self.conversationSM.isActive ? .liveChat : .connected)
                    self.soundFeedback.play(.error, enabled: self.settings.soundFeedbackEnabled)
                    self.showTransientHUD(.error(message: error.localizedDescription), duration: 3.0)
                }
            }
        }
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
        let wasRemote = isRemoteRecording
        audioRecorder.cancelRecording()
        liveAudioStreamer.cancel()
        remoteAudioBuffer.cancel()
        isRemoteRecording = false
        liveAudioSinkBox.finishAndClear()
        liveSessionInitTask?.cancel()
        liveSessionInitTask = nil
        activeRecordingEngine = nil
        currentLiveText = ""
        hudPhase = .hidden
        if wasRemote && bleRemote.isConnected {
            bleRemote.setMicStreaming(false)
            bleRemote.setLED(conversationSM.isActive ? .liveChat : .connected)
        }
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
        if isRemoteRecording {
            if bleRemote.isConnected {
                bleRemote.setMicStreaming(false)
            }
            stopAndTranscribeRemote()
            return
        }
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
            if bleRemote.isConnected {
                bleRemote.setLED(conversationSM.isActive ? .liveChat : .connected)
            }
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

        if bleRemote.isConnected {
            bleRemote.playChime(.sent)
            bleRemote.setLED(conversationSM.isActive ? .liveChat : .connected)
        }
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

        // BLE Hardware Remote callbacks
        bleRemote.onControlEvent = { [weak self] event in
            self?.handleBLERemoteEvent(event)
        }

        bleRemote.onReadyForCommands = { [weak self] in
            self?.syncBLERemoteConfig()
        }

        // Local AI Agent Hook HTTP Server callbacks (127.0.0.1:<port>)
        hookServer.statusProvider = { [weak self] in
            await MainActor.run {
                self?.currentHookStatusSnapshot() ?? RemoteHookStatusSnapshot(
                    ok: false,
                    remoteConnected: false,
                    device: nil,
                    battery: nil,
                    micGain: 6.0,
                    speakerVolume: 70,
                    pttMode: "hybrid",
                    port: 17420
                )
            }
        }

        hookServer.debugProvider = { [weak self] in
            await MainActor.run {
                self?.currentHookDebugSnapshot() ?? RemoteHookDebugSnapshot(
                    ok: false,
                    remoteConnected: false,
                    bleMicStreaming: false,
                    bleAudioFrames: 0,
                    bleLastFrameMsAgo: -1,
                    bleLastAvgDb: -160,
                    lastButtonEvent: "none",
                    conversationState: "inactive",
                    conversationMicSource: "auto",
                    conversationUsingRemoteMic: false,
                    isRemoteRecording: false,
                    micGain: 6.0,
                    noiseReduction: "Std",
                    speakerVolume: 70,
                    pttMode: "hybrid",
                    telemMicRMS: 0,
                    vad: VADDebugSnapshot(
                        running: false, external: false, calibrating: false, speaking: false,
                        avgDb: -160, noiseFloorDb: -55, speechThreshDb: -37, releaseThreshDb: -42,
                        speechElapsedS: 0, silenceElapsedS: 0, vadFrames: 0, lastVadFrameMsAgo: -1
                    )
                )
            }
        }

        hookServer.onSpeak = { [weak self] req in
            guard let self else {
                return RemoteSpeakOutcome(ok: false, target: "skipped", chars: 0, error: "Unavailable")
            }
            return await self.speakToRemote(req)
        }

        hookServer.onChime = { [weak self] name in
            await MainActor.run {
                self?.playRemoteChime(named: name) ?? false
            }
        }

        hookServer.onStopSpeaker = { [weak self] in
            await MainActor.run {
                self?.stopRemoteSpeech()
            }
        }

        hookServer.onConfigPatch = { [weak self] patch in
            await MainActor.run {
                guard let self else {
                    return RemoteHookStatusSnapshot(
                        ok: false,
                        remoteConnected: false,
                        device: nil,
                        battery: nil,
                        micGain: 6.0,
                        speakerVolume: 70,
                        pttMode: "hybrid",
                        port: 17420
                    )
                }
                if let g = patch.micGain {
                    self.settings.remoteMicGain = max(1.0, min(16.0, g))
                }
                if let v = patch.speakerVolume {
                    self.settings.remoteSpeakerVolume = max(0, min(100, v))
                }
                if let m = patch.pttMode, let parsed = RemotePTTMode.fromAPIName(m) {
                    self.settings.remotePTTMode = parsed
                }
                if let h = patch.holdThresholdMs {
                    self.settings.remoteHoldThresholdMs = max(150, min(600, h))
                }
                return self.currentHookStatusSnapshot()
            }
        }

        let remoteBuf = remoteAudioBuffer
        let frameTelem = bleFrameTelemetry
        let convRemoteFlag = conversationUsingRemoteMicFlag
        bleRemote.onAudioFrame = { [weak self] frame in
            frameTelem.record(avgDb: frame.averageDecibels)
            if let info = remoteBuf.append(pcm16LE: frame.pcm16LE, peakDb: frame.peakDecibels) {
                sinkBox.yield(frame.pcm16LE)
                if info.emitLevel {
                    let level = frame.normalizedLevel
                    let elapsed = info.elapsed
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.isRemoteRecording else { return }
                        self.currentElapsed = elapsed
                        self.levelBars.removeFirst()
                        self.levelBars.append(max(0.08, level))
                        self.hudPhase = .recording(
                            mode: self.settings.mode,
                            elapsed: elapsed,
                            levels: self.levelBars,
                            liveText: self.activeRecordingEngine == .geminiLive ? self.currentLiveText : ""
                        )
                    }
                }
                return
            }

            if convRemoteFlag.get() {
                self?.vadMonitor.ingestExternalPCM16kHz(frame.pcm16LE, avgDb: frame.averageDecibels)
            }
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

        settings.$bleRemoteEnabled
            .dropFirst()
            .sink { [weak self] enabled in
                guard let self else { return }
                if enabled {
                    self.bleRemote.start()
                } else {
                    self.bleRemote.stop()
                }
            }
            .store(in: &cancellables)

        settings.$remotePTTMode
            .dropFirst()
            .sink { [weak self] mode in
                guard let self, self.bleRemote.isConnected else { return }
                self.bleRemote.setPTTMode(mode)
            }
            .store(in: &cancellables)

        settings.$remoteMicGain
            .dropFirst()
            .sink { [weak self] gain in
                guard let self, self.bleRemote.isConnected else { return }
                self.bleRemote.setMicGain(gain)
            }
            .store(in: &cancellables)

        settings.$remoteSpeakerVolume
            .dropFirst()
            .sink { [weak self] vol in
                guard let self, self.bleRemote.isConnected else { return }
                self.bleRemote.setVolume(UInt8(clamping: vol))
            }
            .store(in: &cancellables)

        settings.$remoteHoldThresholdMs
            .dropFirst()
            .sink { [weak self] ms in
                guard let self, self.bleRemote.isConnected else { return }
                self.bleRemote.setHoldThresholdMs(ms)
            }
            .store(in: &cancellables)

        settings.$remoteNoiseReduction
            .dropFirst()
            .sink { [weak self] nr in
                guard let self, self.bleRemote.isConnected else { return }
                self.bleRemote.setNoiseReduction(nr)
            }
            .store(in: &cancellables)

        settings.$conversationMicSource
            .dropFirst()
            .sink { [weak self] _ in
                guard let self, self.conversationSM.isActive else { return }
                // Seamlessly switch active Live Chat mic source between Mac and BLE Remote
                if case .listeningIdle = self.conversationSM.state {
                    self.applyConversationEffect(.stopVAD)
                    self.applyConversationEffect(.startVAD)
                }
            }
            .store(in: &cancellables)

        settings.$hookServerEnabled
            .dropFirst()
            .sink { [weak self] enabled in
                guard let self else { return }
                if enabled {
                    self.hookServer.start(port: self.settings.hookServerPort)
                } else {
                    self.hookServer.stop()
                }
            }
            .store(in: &cancellables)

        settings.$hookServerPort
            .dropFirst()
            .sink { [weak self] port in
                guard let self, self.settings.hookServerEnabled else { return }
                self.hookServer.start(port: port)
            }
            .store(in: &cancellables)

        bleRemote.$isConnected
            .receive(on: DispatchQueue.main)
            .sink { [weak self] connected in
                guard let self else { return }
                self.bleRemoteConnected = connected
                if connected {
                    self.bleRemote.setLED(self.conversationSM.isActive ? .liveChat : .connected)
                    if self.conversationSM.isActive && self.settings.conversationMicSource == .auto && !self.isConversationUsingRemoteMic {
                        if case .listeningIdle = self.conversationSM.state {
                            self.applyConversationEffect(.stopVAD)
                            self.applyConversationEffect(.startVAD)
                        }
                    }
                } else {
                    if self.isConversationUsingRemoteMic {
                        self.isConversationUsingRemoteMic = false
                        self.conversationUsingRemoteMicFlag.set(false)
                        if self.conversationSM.isActive && self.settings.conversationMicSource == .auto {
                            self.applyConversationEffect(.stopVAD)
                            self.applyConversationEffect(.startVAD)
                            self.showTransientHUD(.success(message: "Remote disconnected · Live Chat switched to Mac Mic"), duration: 1.8)
                        }
                    }
                }
            }
            .store(in: &cancellables)

        bleRemote.$batteryPercent
            .receive(on: DispatchQueue.main)
            .sink { [weak self] pct in
                self?.bleRemoteBattery = pct
            }
            .store(in: &cancellables)

        bleRemote.$telemetry
            .receive(on: DispatchQueue.main)
            .sink { [weak self] telem in
                self?.bleRemoteTelemetry = telem
            }
            .store(in: &cancellables)

        bleRemote.$statusDescription
            .receive(on: DispatchQueue.main)
            .sink { [weak self] desc in
                self?.bleRemoteStatus = desc
            }
            .store(in: &cancellables)

        hookServer.$isRunning
            .receive(on: DispatchQueue.main)
            .sink { [weak self] running in
                self?.hookServerRunning = running
            }
            .store(in: &cancellables)

        hookServer.$lastError
            .receive(on: DispatchQueue.main)
            .sink { [weak self] err in
                self?.hookServerError = err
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
