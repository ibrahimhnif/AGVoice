import Foundation

public struct HotkeyStateMachine: Sendable {
    public enum State: Equatable, Sendable {
        case idle
        case pressing(startedAt: Date)
        case recordingToggle(enteredAt: Date)
    }

    public enum Event: Equatable, Sendable {
        case shortcutDown(Date)
        case shortcutUp(Date)
        case escapePressed
        case forceStop
    }

    public enum Action: Equatable, Sendable {
        case none
        case startRecording
        case stopAndTranscribe
        case cancelRecording
        case toggleConversationMode
    }

    public private(set) var state: State = .idle
    public var holdThresholdSeconds: TimeInterval
    public var doubleTapWindowSeconds: TimeInterval
    public var doubleTapEnabled: Bool

    public init(
        holdThresholdSeconds: TimeInterval = 0.30,
        doubleTapWindowSeconds: TimeInterval = 0.48,
        doubleTapEnabled: Bool = true
    ) {
        self.holdThresholdSeconds = holdThresholdSeconds
        self.doubleTapWindowSeconds = doubleTapWindowSeconds
        self.doubleTapEnabled = doubleTapEnabled
    }

    public var isRecording: Bool {
        switch state {
        case .idle:
            return false
        case .pressing, .recordingToggle:
            return true
        }
    }

    @discardableResult
    public mutating func handle(_ event: Event) -> Action {
        switch (state, event) {
        case (.idle, .shortcutDown(let now)):
            state = .pressing(startedAt: now)
            return .startRecording

        case (.idle, .shortcutUp),
             (.idle, .escapePressed),
             (.idle, .forceStop):
            return .none

        case (.pressing, .shortcutDown):
            // Ignore OS key auto-repeat while holding the shortcut.
            return .none

        case (.pressing(let startedAt), .shortcutUp(let now)):
            let elapsed = now.timeIntervalSince(startedAt)
            if elapsed + 1e-6 >= holdThresholdSeconds {
                state = .idle
                return .stopAndTranscribe
            } else {
                state = .recordingToggle(enteredAt: now)
                return .none
            }

        case (.pressing, .escapePressed):
            state = .idle
            return .cancelRecording

        case (.pressing, .forceStop):
            state = .idle
            return .stopAndTranscribe

        case (.recordingToggle(let enteredAt), .shortcutDown(let now)):
            let sinceToggle = now.timeIntervalSince(enteredAt)
            state = .idle
            if doubleTapEnabled && sinceToggle <= doubleTapWindowSeconds + 1e-6 {
                return .toggleConversationMode
            }
            return .stopAndTranscribe

        case (.recordingToggle, .shortcutUp):
            return .none

        case (.recordingToggle, .escapePressed):
            state = .idle
            return .cancelRecording

        case (.recordingToggle, .forceStop):
            state = .idle
            return .stopAndTranscribe
        }
    }

    public mutating func reset() {
        state = .idle
    }
}
