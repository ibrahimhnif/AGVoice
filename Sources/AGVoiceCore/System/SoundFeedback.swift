import AppKit
import Foundation

public enum SoundCue {
    case startRecording
    case stopRecording
    case success
    case cancel
    case error
}

public final class SoundFeedback {
    public init() {}

    @MainActor
    public func play(_ cue: SoundCue, enabled: Bool) {
        guard enabled else { return }

        let soundName: String
        let volume: Float
        switch cue {
        case .startRecording:
            soundName = "Tink"
            volume = 0.45
        case .stopRecording:
            soundName = "Pop"
            volume = 0.45
        case .success:
            soundName = "Glass"
            volume = 0.35
        case .cancel:
            soundName = "Funk"
            volume = 0.30
        case .error:
            soundName = "Basso"
            volume = 0.45
        }

        if let sound = NSSound(named: NSSound.Name(soundName)) {
            sound.volume = volume
            sound.play()
        }
    }
}
