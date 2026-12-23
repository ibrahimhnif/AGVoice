import CoreGraphics
import Foundation

/// Behavior mode for the top Orange PTT / Mic button on AGVoice Remote (synced to ESP32-S3 NVS).
public enum RemotePTTMode: Int, CaseIterable, Identifiable, Codable, Sendable {
    case hybrid = 0
    case pushToTalk = 1
    case tapToSpeak = 2

    public var id: Int { rawValue }

    public var displayName: String {
        switch self {
        case .hybrid: return "Hybrid (Hold = PTT · Tap = Toggle)"
        case .pushToTalk: return "Push-to-Talk Only (Hold to Speak)"
        case .tapToSpeak: return "Tap-to-Speak Only (Tap to Start/Stop)"
        }
    }

    public var apiName: String {
        switch self {
        case .hybrid: return "hybrid"
        case .pushToTalk: return "ptt"
        case .tapToSpeak: return "tap"
        }
    }

    public static func fromAPIName(_ name: String) -> RemotePTTMode? {
        switch name.lowercased() {
        case "hybrid": return .hybrid
        case "ptt", "hold", "push_to_talk", "pushtotalk": return .pushToTalk
        case "tap", "toggle", "tap_to_speak", "taptospeak": return .tapToSpeak
        default: return nil
        }
    }
}

/// TTS engine used for AI Agent Speaker Hooks & Remote voice playback.
public enum RemoteTTSEngine: String, CaseIterable, Identifiable, Codable, Sendable {
    case geminiLiveStream
    case geminiTTS
    case macOSSay

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .geminiLiveStream: return "Gemini Live Audio Stream (Real-Time · Natural)"
        case .geminiTTS: return "Gemini Native TTS (Verbatim · Natural)"
        case .macOSSay: return "macOS Offline say (Local)"
        }
    }

    public static func fromAPIName(_ name: String) -> RemoteTTSEngine? {
        switch name.lowercased() {
        case "gemini_live", "geminilive", "live", "geminilivestream": return .geminiLiveStream
        case "gemini_tts", "geminitts", "tts": return .geminiTTS
        case "macos", "say", "macossay", "offline": return .macOSSay
        default: return nil
        }
    }
}

/// Curated Gemini prebuilt voices (natural Indonesian & English).
public struct GeminiVoicePreset: Identifiable, Hashable, Sendable {
    public let id: String
    public let label: String

    public static let all: [GeminiVoicePreset] = [
        GeminiVoicePreset(id: "Kore", label: "Kore — Clear & Natural (Default)"),
        GeminiVoicePreset(id: "Puck", label: "Puck — Upbeat & Casual"),
        GeminiVoicePreset(id: "Aoede", label: "Aoede — Warm & Conversational"),
        GeminiVoicePreset(id: "Zephyr", label: "Zephyr — Bright & Friendly"),
        GeminiVoicePreset(id: "Fenrir", label: "Fenrir — Deep & Confident"),
        GeminiVoicePreset(id: "Charon", label: "Charon — Calm & Informative"),
        GeminiVoicePreset(id: "Leda", label: "Leda — Crisp & Youthful"),
        GeminiVoicePreset(id: "Orus", label: "Orus — Steady & Articulate"),
    ]
}

/// On-device ESP32-S3 speech noise reduction DSP mode (synced to ESP32 NVS).
public enum RemoteNoiseReductionMode: Int, CaseIterable, Identifiable, Codable, Sendable {
    case off = 0
    case standard = 1
    case strong = 2

    public var id: Int { rawValue }

    public var displayName: String {
        switch self {
        case .off: return "Off (Raw Mic)"
        case .standard: return "Standard (100Hz HPF + Soft Gate + Limiter)"
        case .strong: return "Strong (Aggressive Fan/AC Reduction)"
        }
    }

    public var shortName: String {
        switch self {
        case .off: return "Off"
        case .standard: return "Std"
        case .strong: return "Strong"
        }
    }
}

/// Input microphone source for Hands-Free Live Chat (Pinned Target).
public enum ConversationMicSource: String, CaseIterable, Identifiable, Codable, Sendable {
    case auto
    case macMic
    case remoteBLE

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto: return "Auto (AGVoice Remote if connected, else Mac)"
        case .macMic: return "Mac Built-in / System Microphone"
        case .remoteBLE: return "AGVoice Remote Mic (BLE Only)"
        }
    }
}

/// Configurable action triggered by a physical button tap or hold on AGVoice Remote (BLE).
public enum RemoteButtonAction: Codable, Equatable, Sendable {
    case toggleLiveChat
    case toggleLiveChatPause
    case repinTarget
    case cancelOrClear
    case cycleMode
    case sendDraftNow
    case keyboardShortcut(HotkeyShortcut)
    case none

    public enum Kind: String, CaseIterable, Identifiable {
        case toggleLiveChat
        case toggleLiveChatPause
        case repinTarget
        case cancelOrClear
        case cycleMode
        case sendDraftNow
        case keyboardShortcut
        case none

        public var id: String { rawValue }

        public var displayName: String {
            switch self {
            case .toggleLiveChat: return "Toggle Live Chat (Pin)"
            case .toggleLiveChatPause: return "Pause / Resume Live Chat (Pin)"
            case .repinTarget: return "Re-pin Focused Textbox"
            case .cancelOrClear: return "Cancel / Clear Draft"
            case .cycleMode: return "Cycle Mode (Smart/Verbatim/Formal)"
            case .sendDraftNow: return "Send Live Chat Draft Now"
            case .keyboardShortcut: return "Keyboard Shortcut…"
            case .none: return "Disabled"
            }
        }
    }

    public var kind: Kind {
        switch self {
        case .toggleLiveChat: return .toggleLiveChat
        case .toggleLiveChatPause: return .toggleLiveChatPause
        case .repinTarget: return .repinTarget
        case .cancelOrClear: return .cancelOrClear
        case .cycleMode: return .cycleMode
        case .sendDraftNow: return .sendDraftNow
        case .keyboardShortcut: return .keyboardShortcut
        case .none: return .none
        }
    }

    public var shortcut: HotkeyShortcut? {
        if case .keyboardShortcut(let sc) = self { return sc }
        return nil
    }

    public var displayString: String {
        switch self {
        case .keyboardShortcut(let sc):
            return "Shortcut: \(sc.displayString)"
        default:
            return kind.displayName
        }
    }

    public static func defaultFor(kind: Kind, existingShortcut: HotkeyShortcut? = nil) -> RemoteButtonAction {
        switch kind {
        case .toggleLiveChat: return .toggleLiveChat
        case .toggleLiveChatPause: return .toggleLiveChatPause
        case .repinTarget: return .repinTarget
        case .cancelOrClear: return .cancelOrClear
        case .cycleMode: return .cycleMode
        case .sendDraftNow: return .sendDraftNow
        case .keyboardShortcut:
            return .keyboardShortcut(existingShortcut ?? HotkeyShortcut(keyCode: 36, modifiers: [])) // Return
        case .none: return .none
        }
    }

    // Common handy presets for remote buttons
    public static let presetReturn = HotkeyShortcut(keyCode: 36, modifiers: [])
    public static let presetCmdReturn = HotkeyShortcut(keyCode: 36, modifiers: .maskCommand)
    public static let presetRightArrow = HotkeyShortcut(keyCode: 124, modifiers: [])
    public static let presetLeftArrow = HotkeyShortcut(keyCode: 123, modifiers: [])
    public static let presetSpace = HotkeyShortcut(keyCode: 49, modifiers: [])
}
