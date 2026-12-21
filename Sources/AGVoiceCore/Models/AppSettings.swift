import Combine
import Foundation
import ServiceManagement

public final class AppSettings: ObservableObject {
    public static let defaultModelId = "gemini-4-hydrogen-low"
    public static let defaultGeminiLiveModelId = "gemini-transcribe-live-1"
    public static let defaultGeminiCleanupModelId = "gemini-3.5-flash-lite"
    public static let defaultSkydiveModelId = "gemini-live-1"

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
        static let skydiveModelId = "agvoice.skydiveModelId"
        static let skydiveMode = "agvoice.skydiveMode"
        static let skydiveVoiceName = "agvoice.skydiveVoiceName"
        static let skydiveIdleSleepSeconds = "agvoice.skydiveIdleSleepSeconds"
        static let skydiveMaxImageDimension = "agvoice.skydiveMaxImageDimension"
        static let skydiveMaxToolSteps = "agvoice.skydiveMaxToolSteps"
        static let skydiveSpeakerEchoGuard = "agvoice.skydiveSpeakerEchoGuard"
        static let skydiveAutoSnapshotOnSpeech = "agvoice.skydiveAutoSnapshotOnSpeech"
        static let skydiveAutopilotFrameInterval = "agvoice.skydiveAutopilotFrameInterval"
        static let skydiveAutopilotMaxSteps = "agvoice.skydiveAutopilotMaxSteps"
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

    @Published public var skydiveModelId: String {
        didSet { defaults.set(skydiveModelId, forKey: Keys.skydiveModelId) }
    }

    @Published public var skydiveMode: SkydiveMode {
        didSet { defaults.set(skydiveMode.rawValue, forKey: Keys.skydiveMode) }
    }

    @Published public var skydiveVoiceName: String {
        didSet { defaults.set(skydiveVoiceName, forKey: Keys.skydiveVoiceName) }
    }

    @Published public var skydiveIdleSleepSeconds: TimeInterval {
        didSet { defaults.set(skydiveIdleSleepSeconds, forKey: Keys.skydiveIdleSleepSeconds) }
    }

    @Published public var skydiveMaxImageDimension: Int {
        didSet { defaults.set(skydiveMaxImageDimension, forKey: Keys.skydiveMaxImageDimension) }
    }

    @Published public var skydiveMaxToolSteps: Int {
        didSet { defaults.set(skydiveMaxToolSteps, forKey: Keys.skydiveMaxToolSteps) }
    }

    @Published public var skydiveSpeakerEchoGuard: Bool {
        didSet { defaults.set(skydiveSpeakerEchoGuard, forKey: Keys.skydiveSpeakerEchoGuard) }
    }

    @Published public var skydiveAutoSnapshotOnSpeech: Bool {
        didSet { defaults.set(skydiveAutoSnapshotOnSpeech, forKey: Keys.skydiveAutoSnapshotOnSpeech) }
    }

    @Published public var skydiveAutopilotFrameInterval: TimeInterval {
        didSet { defaults.set(skydiveAutopilotFrameInterval, forKey: Keys.skydiveAutopilotFrameInterval) }
    }

    @Published public var skydiveAutopilotMaxSteps: Int {
        didSet { defaults.set(skydiveAutopilotMaxSteps, forKey: Keys.skydiveAutopilotMaxSteps) }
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

        self.skydiveModelId = defaults.string(forKey: Keys.skydiveModelId) ?? Self.defaultSkydiveModelId
        if let rawSkydiveMode = defaults.string(forKey: Keys.skydiveMode),
           let parsedSkydiveMode = SkydiveMode(rawValue: rawSkydiveMode) {
            self.skydiveMode = parsedSkydiveMode
        } else {
            self.skydiveMode = .coach
        }
        self.skydiveVoiceName = defaults.string(forKey: Keys.skydiveVoiceName) ?? "Auto"

        let storedSleep = defaults.double(forKey: Keys.skydiveIdleSleepSeconds)
        self.skydiveIdleSleepSeconds = storedSleep > 0 ? storedSleep : 25.0

        let storedMaxDim = defaults.integer(forKey: Keys.skydiveMaxImageDimension)
        self.skydiveMaxImageDimension = storedMaxDim > 0 ? storedMaxDim : 1024

        let storedMaxSteps = defaults.integer(forKey: Keys.skydiveMaxToolSteps)
        self.skydiveMaxToolSteps = storedMaxSteps > 0 ? storedMaxSteps : 6
        self.skydiveSpeakerEchoGuard = defaults.object(forKey: Keys.skydiveSpeakerEchoGuard) as? Bool ?? true
        self.skydiveAutoSnapshotOnSpeech = defaults.object(forKey: Keys.skydiveAutoSnapshotOnSpeech) as? Bool ?? true

        let storedInterval = defaults.double(forKey: Keys.skydiveAutopilotFrameInterval)
        self.skydiveAutopilotFrameInterval = storedInterval > 0 ? storedInterval : 2.0

        let storedAutoSteps = defaults.integer(forKey: Keys.skydiveAutopilotMaxSteps)
        self.skydiveAutopilotMaxSteps = storedAutoSteps > 0 ? storedAutoSteps : 15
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
