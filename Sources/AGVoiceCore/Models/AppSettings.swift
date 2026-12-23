import Combine
import Foundation
import ServiceManagement

public final class AppSettings: ObservableObject {
    public static let defaultModelId = "gemini-4-hydrogen-low"
    public static let defaultGeminiLiveModelId = "gemini-transcribe-live-1"
    public static let defaultGeminiCleanupModelId = "gemini-3.5-flash-lite"

    private let defaults: UserDefaults

    private enum Keys {
        static let engine = "agvoice.engine"
        static let mode = "agvoice.mode"
        static let modelId = "agvoice.modelId"
        static let geminiLiveModelId = "agvoice.geminiLiveModelId"
        static let geminiCleanupModelId = "agvoice.geminiCleanupModelId"
        static let shortcut = "agvoice.shortcut"
        static let conversationShortcut = "agvoice.conversationShortcut"
        static let allowDoubleTapConversation = "agvoice.allowDoubleTapConversation"
        static let holdThreshold = "agvoice.holdThreshold"
        static let autoPaste = "agvoice.autoPaste"
        static let restoreClipboard = "agvoice.restoreClipboard"
        static let soundFeedback = "agvoice.soundFeedback"
        static let alwaysShowFloatingPill = "agvoice.alwaysShowFloatingPill"
        static let customVocabulary = "agvoice.customVocabulary"
        static let agyExecutablePath = "agvoice.agyExecutablePath"
        static let conversationSilenceSeconds = "agvoice.conversationSilenceSeconds"
        static let conversationCountdownSeconds = "agvoice.conversationCountdownSeconds"
        static let conversationAutoEnter = "agvoice.conversationAutoEnter"
        static let conversationTypingGuard = "agvoice.conversationTypingGuard"
        static let conversationMicSource = "agvoice.conversationMicSource"
        static let bleRemoteEnabled = "agvoice.bleRemoteEnabled"
        static let remotePTTMode = "agvoice.remotePTTMode"
        static let remoteMicGain = "agvoice.remoteMicGain"
        static let remoteSpeakerVolume = "agvoice.remoteSpeakerVolume"
        static let remoteHoldThresholdMs = "agvoice.remoteHoldThresholdMs"
        static let remoteNoiseReduction = "agvoice.remoteNoiseReduction"
        static let remotePinTapAction = "agvoice.remotePinTapAction"
        static let remotePinHoldAction = "agvoice.remotePinHoldAction"
        static let remoteCancelTapAction = "agvoice.remoteCancelTapAction"
        static let remoteCancelHoldAction = "agvoice.remoteCancelHoldAction"
        static let hookServerEnabled = "agvoice.hookServerEnabled"
        static let hookServerPort = "agvoice.hookServerPort"
        static let hookTTSEngine = "agvoice.hookTTSEngine"
        static let hookGeminiVoice = "agvoice.hookGeminiVoice"
        static let hookGeminiLiveAudioModelId = "agvoice.hookGeminiLiveAudioModelId"
        static let hookGeminiTTSModelId = "agvoice.hookGeminiTTSModelId"
        static let hookTTSVoice = "agvoice.hookTTSVoice"
        static let hookTTSRate = "agvoice.hookTTSRate"
        static let hookFallbackToMacSpeaker = "agvoice.hookFallbackToMacSpeaker"
    }

    @Published public var engine: TranscriptionEngine {
        didSet { defaults.set(engine.rawValue, forKey: Keys.engine) }
    }

    @Published public var mode: TranscriptionMode {
        didSet { defaults.set(mode.rawValue, forKey: Keys.mode) }
    }

    @Published public var modelId: String {
        didSet { defaults.set(modelId, forKey: Keys.modelId) }
    }

    @Published public var geminiLiveModelId: String {
        didSet { defaults.set(geminiLiveModelId, forKey: Keys.geminiLiveModelId) }
    }

    @Published public var geminiCleanupModelId: String {
        didSet { defaults.set(geminiCleanupModelId, forKey: Keys.geminiCleanupModelId) }
    }

    @Published public var shortcut: HotkeyShortcut {
        didSet {
            if let data = try? JSONEncoder().encode(shortcut) {
                defaults.set(data, forKey: Keys.shortcut)
            }
        }
    }

    @Published public var conversationShortcut: HotkeyShortcut? {
        didSet {
            if let conversationShortcut, let data = try? JSONEncoder().encode(conversationShortcut) {
                defaults.set(data, forKey: Keys.conversationShortcut)
            } else {
                defaults.removeObject(forKey: Keys.conversationShortcut)
            }
        }
    }

    @Published public var allowDoubleTapConversation: Bool {
        didSet { defaults.set(allowDoubleTapConversation, forKey: Keys.allowDoubleTapConversation) }
    }

    @Published public var holdThresholdSeconds: TimeInterval {
        didSet { defaults.set(holdThresholdSeconds, forKey: Keys.holdThreshold) }
    }

    @Published public var autoPasteEnabled: Bool {
        didSet { defaults.set(autoPasteEnabled, forKey: Keys.autoPaste) }
    }

    @Published public var restoreClipboardEnabled: Bool {
        didSet { defaults.set(restoreClipboardEnabled, forKey: Keys.restoreClipboard) }
    }

    @Published public var soundFeedbackEnabled: Bool {
        didSet { defaults.set(soundFeedbackEnabled, forKey: Keys.soundFeedback) }
    }

    @Published public var alwaysShowFloatingPill: Bool {
        didSet { defaults.set(alwaysShowFloatingPill, forKey: Keys.alwaysShowFloatingPill) }
    }

    @Published public var customVocabulary: String {
        didSet { defaults.set(customVocabulary, forKey: Keys.customVocabulary) }
    }

    @Published public var agyExecutablePath: String {
        didSet { defaults.set(agyExecutablePath, forKey: Keys.agyExecutablePath) }
    }

    @Published public var conversationSilenceSeconds: TimeInterval {
        didSet { defaults.set(conversationSilenceSeconds, forKey: Keys.conversationSilenceSeconds) }
    }

    @Published public var conversationCountdownSeconds: TimeInterval {
        didSet { defaults.set(conversationCountdownSeconds, forKey: Keys.conversationCountdownSeconds) }
    }

    @Published public var conversationAutoEnter: Bool {
        didSet { defaults.set(conversationAutoEnter, forKey: Keys.conversationAutoEnter) }
    }

    @Published public var conversationTypingGuard: Bool {
        didSet { defaults.set(conversationTypingGuard, forKey: Keys.conversationTypingGuard) }
    }

    @Published public var conversationMicSource: ConversationMicSource {
        didSet { defaults.set(conversationMicSource.rawValue, forKey: Keys.conversationMicSource) }
    }

    @Published public var bleRemoteEnabled: Bool {
        didSet { defaults.set(bleRemoteEnabled, forKey: Keys.bleRemoteEnabled) }
    }

    @Published public var remotePTTMode: RemotePTTMode {
        didSet { defaults.set(remotePTTMode.rawValue, forKey: Keys.remotePTTMode) }
    }

    @Published public var remoteMicGain: Double {
        didSet { defaults.set(remoteMicGain, forKey: Keys.remoteMicGain) }
    }

    @Published public var remoteSpeakerVolume: Int {
        didSet { defaults.set(remoteSpeakerVolume, forKey: Keys.remoteSpeakerVolume) }
    }

    @Published public var remoteHoldThresholdMs: Int {
        didSet { defaults.set(remoteHoldThresholdMs, forKey: Keys.remoteHoldThresholdMs) }
    }

    @Published public var remoteNoiseReduction: RemoteNoiseReductionMode {
        didSet { defaults.set(remoteNoiseReduction.rawValue, forKey: Keys.remoteNoiseReduction) }
    }

    @Published public var remotePinTapAction: RemoteButtonAction {
        didSet { Self.saveAction(remotePinTapAction, key: Keys.remotePinTapAction, to: defaults) }
    }

    @Published public var remotePinHoldAction: RemoteButtonAction {
        didSet { Self.saveAction(remotePinHoldAction, key: Keys.remotePinHoldAction, to: defaults) }
    }

    @Published public var remoteCancelTapAction: RemoteButtonAction {
        didSet { Self.saveAction(remoteCancelTapAction, key: Keys.remoteCancelTapAction, to: defaults) }
    }

    @Published public var remoteCancelHoldAction: RemoteButtonAction {
        didSet { Self.saveAction(remoteCancelHoldAction, key: Keys.remoteCancelHoldAction, to: defaults) }
    }

    @Published public var hookServerEnabled: Bool {
        didSet { defaults.set(hookServerEnabled, forKey: Keys.hookServerEnabled) }
    }

    @Published public var hookServerPort: Int {
        didSet { defaults.set(hookServerPort, forKey: Keys.hookServerPort) }
    }

    @Published public var hookTTSEngine: RemoteTTSEngine {
        didSet { defaults.set(hookTTSEngine.rawValue, forKey: Keys.hookTTSEngine) }
    }

    @Published public var hookGeminiVoice: String {
        didSet { defaults.set(hookGeminiVoice, forKey: Keys.hookGeminiVoice) }
    }

    @Published public var hookGeminiLiveAudioModelId: String {
        didSet { defaults.set(hookGeminiLiveAudioModelId, forKey: Keys.hookGeminiLiveAudioModelId) }
    }

    @Published public var hookGeminiTTSModelId: String {
        didSet { defaults.set(hookGeminiTTSModelId, forKey: Keys.hookGeminiTTSModelId) }
    }

    @Published public var hookTTSVoice: String {
        didSet { defaults.set(hookTTSVoice, forKey: Keys.hookTTSVoice) }
    }

    @Published public var hookTTSRate: Int {
        didSet { defaults.set(hookTTSRate, forKey: Keys.hookTTSRate) }
    }

    @Published public var hookFallbackToMacSpeaker: Bool {
        didSet { defaults.set(hookFallbackToMacSpeaker, forKey: Keys.hookFallbackToMacSpeaker) }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        if let rawEngine = defaults.string(forKey: Keys.engine),
           let parsedEngine = TranscriptionEngine(rawValue: rawEngine) {
            self.engine = parsedEngine
        } else {
            self.engine = .antigravityACP
        }

        if let rawMode = defaults.string(forKey: Keys.mode),
           let parsed = TranscriptionMode(rawValue: rawMode) {
            self.mode = parsed
        } else {
            self.mode = .smartCleanup
        }

        self.modelId = defaults.string(forKey: Keys.modelId) ?? Self.defaultModelId
        self.geminiLiveModelId = defaults.string(forKey: Keys.geminiLiveModelId) ?? Self.defaultGeminiLiveModelId
        self.geminiCleanupModelId = defaults.string(forKey: Keys.geminiCleanupModelId) ?? Self.defaultGeminiCleanupModelId

        if let data = defaults.data(forKey: Keys.shortcut),
           let decoded = try? JSONDecoder().decode(HotkeyShortcut.self, from: data) {
            self.shortcut = decoded
        } else {
            self.shortcut = .defaultShortcut
        }

        if let convData = defaults.data(forKey: Keys.conversationShortcut),
           let decodedConv = try? JSONDecoder().decode(HotkeyShortcut.self, from: convData) {
            self.conversationShortcut = decodedConv
        } else {
            self.conversationShortcut = nil
        }

        self.allowDoubleTapConversation = defaults.object(forKey: Keys.allowDoubleTapConversation) as? Bool ?? true

        let storedHold = defaults.double(forKey: Keys.holdThreshold)
        self.holdThresholdSeconds = storedHold > 0 ? storedHold : 0.30

        self.autoPasteEnabled = defaults.object(forKey: Keys.autoPaste) as? Bool ?? true
        self.restoreClipboardEnabled = defaults.object(forKey: Keys.restoreClipboard) as? Bool ?? true
        self.soundFeedbackEnabled = defaults.object(forKey: Keys.soundFeedback) as? Bool ?? true
        self.alwaysShowFloatingPill = defaults.object(forKey: Keys.alwaysShowFloatingPill) as? Bool ?? true
        self.customVocabulary = defaults.string(forKey: Keys.customVocabulary) ?? ""
        self.agyExecutablePath = defaults.string(forKey: Keys.agyExecutablePath) ?? ""

        let storedSilence = defaults.double(forKey: Keys.conversationSilenceSeconds)
        self.conversationSilenceSeconds = storedSilence > 0 ? storedSilence : 1.00

        let storedCountdown = defaults.double(forKey: Keys.conversationCountdownSeconds)
        self.conversationCountdownSeconds = storedCountdown > 0 ? storedCountdown : 1.00

        self.conversationAutoEnter = defaults.object(forKey: Keys.conversationAutoEnter) as? Bool ?? true
        self.conversationTypingGuard = defaults.object(forKey: Keys.conversationTypingGuard) as? Bool ?? true
        if let rawMicSrc = defaults.string(forKey: Keys.conversationMicSource),
           let parsedMicSrc = ConversationMicSource(rawValue: rawMicSrc) {
            self.conversationMicSource = parsedMicSrc
        } else {
            self.conversationMicSource = .auto
        }
        self.bleRemoteEnabled = defaults.object(forKey: Keys.bleRemoteEnabled) as? Bool ?? true
        if let rawPtt = defaults.object(forKey: Keys.remotePTTMode) as? Int,
           let parsedPtt = RemotePTTMode(rawValue: rawPtt) {
            self.remotePTTMode = parsedPtt
        } else {
            self.remotePTTMode = .hybrid
        }
        let storedGain = defaults.double(forKey: Keys.remoteMicGain)
        self.remoteMicGain = (storedGain >= 1.0 && storedGain <= 16.0) ? storedGain : 6.0
        if let storedVol = defaults.object(forKey: Keys.remoteSpeakerVolume) as? Int {
            self.remoteSpeakerVolume = max(0, min(100, storedVol))
        } else {
            self.remoteSpeakerVolume = 70
        }
        if let storedHoldMs = defaults.object(forKey: Keys.remoteHoldThresholdMs) as? Int {
            self.remoteHoldThresholdMs = max(150, min(600, storedHoldMs))
        } else {
            self.remoteHoldThresholdMs = 300
        }
        if let rawNR = defaults.object(forKey: Keys.remoteNoiseReduction) as? Int,
           let parsedNR = RemoteNoiseReductionMode(rawValue: rawNR) {
            self.remoteNoiseReduction = parsedNR
        } else {
            self.remoteNoiseReduction = .standard
        }
        self.remotePinTapAction = Self.loadAction(key: Keys.remotePinTapAction, from: defaults) ?? .toggleLiveChat
        self.remotePinHoldAction = Self.loadAction(key: Keys.remotePinHoldAction, from: defaults) ?? .repinTarget
        self.remoteCancelTapAction = Self.loadAction(key: Keys.remoteCancelTapAction, from: defaults) ?? .toggleLiveChatPause
        self.remoteCancelHoldAction = Self.loadAction(key: Keys.remoteCancelHoldAction, from: defaults) ?? .cycleMode

        self.hookServerEnabled = defaults.object(forKey: Keys.hookServerEnabled) as? Bool ?? true
        let storedPort = defaults.integer(forKey: Keys.hookServerPort)
        self.hookServerPort = (storedPort >= 1024 && storedPort <= 65535) ? storedPort : 17420
        if let rawTTSEng = defaults.string(forKey: Keys.hookTTSEngine),
           let parsedTTSEng = RemoteTTSEngine(rawValue: rawTTSEng) {
            self.hookTTSEngine = parsedTTSEng
        } else {
            self.hookTTSEngine = .geminiLiveStream
        }
        self.hookGeminiVoice = defaults.string(forKey: Keys.hookGeminiVoice) ?? "Kore"
        self.hookGeminiLiveAudioModelId = defaults.string(forKey: Keys.hookGeminiLiveAudioModelId) ?? GeminiSpeechClient.defaultLiveAudioModel
        self.hookGeminiTTSModelId = defaults.string(forKey: Keys.hookGeminiTTSModelId) ?? GeminiSpeechClient.defaultRESTTTSModel
        self.hookTTSVoice = defaults.string(forKey: Keys.hookTTSVoice) ?? ""
        let storedRate = defaults.integer(forKey: Keys.hookTTSRate)
        self.hookTTSRate = (storedRate >= 120 && storedRate <= 280) ? storedRate : 195
        self.hookFallbackToMacSpeaker = defaults.object(forKey: Keys.hookFallbackToMacSpeaker) as? Bool ?? true
    }

    public func resetRemoteButtonActions() {
        remotePTTMode = .hybrid
        remoteHoldThresholdMs = 300
        remoteMicGain = 6.0
        remoteSpeakerVolume = 70
        remoteNoiseReduction = .standard
        remotePinTapAction = .toggleLiveChat
        remotePinHoldAction = .repinTarget
        remoteCancelTapAction = .toggleLiveChatPause
        remoteCancelHoldAction = .cycleMode
    }

    private static func saveAction(_ action: RemoteButtonAction, key: String, to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(action) {
            defaults.set(data, forKey: key)
        }
    }

    private static func loadAction(key: String, from defaults: UserDefaults) -> RemoteButtonAction? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(RemoteButtonAction.self, from: data)
    }

    public var launchAtLoginEnabled: Bool {
        get {
            SMAppService.mainApp.status == .enabled
        }
        set {
            do {
                if newValue {
                    try SMAppService.mainApp.register()
                } else {
                    try SMAppService.mainApp.unregister()
                }
                objectWillChange.send()
            } catch {
                // Fails only when running unsigned outside an .app bundle; ignore silently.
            }
        }
    }
}
