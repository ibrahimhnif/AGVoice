import Foundation

public enum TranscriptionEngine: String, CaseIterable, Codable, Identifiable, Sendable {
    case antigravityACP = "antigravity_acp"
    case geminiLive = "gemini_live"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .antigravityACP:
            return "Antigravity ACP (Ultra)"
        case .geminiLive:
            return "Gemini Live (Real-time API)"
        }
    }

    public var shortLabel: String {
        switch self {
        case .antigravityACP:
            return "ACP"
        case .geminiLive:
            return "Live"
        }
    }

    public var summary: String {
        switch self {
        case .antigravityACP:
            return "Uses your Antigravity Ultra login via agy acp (~3s, no API key needed)."
        case .geminiLive:
            return "Real-time audio streaming via Gemini Live WebSocket (<0.5s live preview, uses your Gemini API key)."
        }
    }
}
