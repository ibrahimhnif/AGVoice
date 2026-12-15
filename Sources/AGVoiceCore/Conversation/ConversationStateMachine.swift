import Foundation

public enum ConversationDecision: String, Codable, Equatable, Sendable {
    case send
    case hold
    case ignore
}

public struct ConversationEvaluationResult: Equatable, Sendable {
    public let transcript: String
    public let decision: ConversationDecision

    public init(transcript: String, decision: ConversationDecision) {
        self.transcript = transcript
        self.decision = decision
    }
}

public struct ConversationStateMachine: Sendable {
    public enum State: Equatable, Sendable {
        case inactive
        case listeningIdle
        case speaking(draft: String)
        case evaluating(previousDraft: String)
        case buffering(draft: String)
        case countdown(text: String, remaining: TimeInterval, waitingForTyping: Bool)
        case injecting(text: String)
        case paused(draft: String)
        case pausedByManual(previousDraft: String)
        case targetLost(unsentText: String)
    }

    public enum Event: Equatable, Sendable {
        case startSession
        case stopSession
        case speechDetected
        case silenceDetected
        case evaluationCompleted(ConversationEvaluationResult)
        case evaluationFailed
        case countdownTick(delta: TimeInterval, userActivelyTyping: Bool)
        case sendNow
        case holdDraft
        case clearDraft
        case injectionSucceeded
        case injectionTargetLost(text: String)
        case targetRepinned
        case pause
        case resume
        case manualDictationStarted
        case manualDictationFinished
    }

    public enum Effect: Equatable, Sendable {
        case none
        case startVAD
        case stopVAD
        case evaluateSegment(existingDraft: String)
        case injectText(String)
    }

    public private(set) var state: State = .inactive
    public var countdownDurationSeconds: TimeInterval

    public init(countdownDurationSeconds: TimeInterval = 1.5) {
        self.countdownDurationSeconds = countdownDurationSeconds
    }

    public var isActive: Bool {
        state != .inactive
    }

    public var currentDraft: String {
        switch state {
        case .speaking(let draft),
             .buffering(let draft),
             .paused(let draft):
            return draft
        case .evaluating(let previousDraft),
             .pausedByManual(let previousDraft):
            return previousDraft
        case .countdown(let text, _, _),
             .injecting(let text),
             .targetLost(let text):
            return text
        case .inactive, .listeningIdle:
            return ""
        }
    }

    @discardableResult
    public mutating func handle(_ event: Event) -> Effect {
        switch (state, event) {
        // MARK: Session lifecycle
        case (.inactive, .startSession):
            state = .listeningIdle
            return .startVAD

        case (_, .stopSession):
            guard state != .inactive else { return .none }
            state = .inactive
            return .stopVAD

        // MARK: Speech & Silence Detection
        case (.listeningIdle, .speechDetected):
            state = .speaking(draft: "")
            return .none

        case (.buffering(let draft), .speechDetected):
            state = .speaking(draft: draft)
            return .none

        case (.countdown(let text, _, _), .speechDetected):
            // User started speaking again during countdown -> cancel auto-send and keep text as draft!
            state = .speaking(draft: text)
            return .none

        case (.speaking(let draft), .silenceDetected):
            state = .evaluating(previousDraft: draft)
            return .evaluateSegment(existingDraft: draft)

        // MARK: Evaluation Result
        case (.evaluating(let previousDraft), .evaluationCompleted(let result)):
            let cleaned = result.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            switch result.decision {
            case .ignore:
                if previousDraft.isEmpty {
                    state = .listeningIdle
                } else {
                    state = .buffering(draft: previousDraft)
                }
                return .none

            case .hold:
                let combined = !cleaned.isEmpty ? cleaned : previousDraft
                if combined.isEmpty {
                    state = .listeningIdle
                } else {
                    state = .buffering(draft: combined)
                }
                return .none

            case .send:
                let finalText = !cleaned.isEmpty ? cleaned : previousDraft
                if finalText.isEmpty {
                    state = .listeningIdle
                } else {
                    state = .countdown(text: finalText, remaining: countdownDurationSeconds, waitingForTyping: false)
                }
                return .none
            }

        case (.evaluating(let previousDraft), .evaluationFailed):
            state = previousDraft.isEmpty ? .listeningIdle : .buffering(draft: previousDraft)
            return .none

        // MARK: Countdown & Typing Guard
        case (.countdown(let text, let remaining, _), .countdownTick(let delta, let userActivelyTyping)):
            if userActivelyTyping {
                // Hold countdown while user is actively typing in another app
                state = .countdown(text: text, remaining: max(remaining, 0.35), waitingForTyping: true)
                return .none
            }
            let next = remaining - delta
            if next <= 0.001 {
                state = .injecting(text: text)
                return .injectText(text)
            } else {
                state = .countdown(text: text, remaining: next, waitingForTyping: false)
                return .none
            }

        case (.countdown(let text, _, _), .sendNow):
            state = .injecting(text: text)
            return .injectText(text)

        case (.buffering(let draft), .sendNow):
            guard !draft.isEmpty else { return .none }
            state = .injecting(text: draft)
            return .injectText(draft)

        case (.countdown(let text, _, _), .holdDraft):
            state = .buffering(draft: text)
            return .none

        case (.countdown, .clearDraft),
             (.buffering, .clearDraft),
             (.speaking, .clearDraft):
            state = .listeningIdle
            return .none

        // MARK: Injection Completion
        case (.injecting, .injectionSucceeded):
            state = .listeningIdle
            return .none

        case (.injecting, .injectionTargetLost(let text)):
            state = .targetLost(unsentText: text)
            return .stopVAD

        case (.targetLost, .targetRepinned):
            state = .listeningIdle
            return .startVAD

        // MARK: Pause / Resume
        case (.listeningIdle, .pause),
             (.speaking, .pause),
             (.buffering, .pause),
             (.countdown, .pause),
             (.evaluating, .pause):
            let savedDraft = currentDraft
            state = .paused(draft: savedDraft)
            return .stopVAD

        case (.paused(let draft), .resume):
            state = draft.isEmpty ? .listeningIdle : .buffering(draft: draft)
            return .startVAD

        // MARK: Seamless Hand-off with Manual Single-Shot Dictation (Right Ctrl)
        case (.listeningIdle, .manualDictationStarted),
             (.speaking, .manualDictationStarted),
             (.buffering, .manualDictationStarted),
             (.countdown, .manualDictationStarted),
             (.evaluating, .manualDictationStarted):
            let savedDraft = currentDraft
            state = .pausedByManual(previousDraft: savedDraft)
            return .stopVAD

        case (.pausedByManual(let previousDraft), .manualDictationFinished):
            state = previousDraft.isEmpty ? .listeningIdle : .buffering(draft: previousDraft)
            return .startVAD

        default:
            return .none
        }
    }
}
