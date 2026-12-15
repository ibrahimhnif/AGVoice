import Foundation

public struct HistoryItem: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let text: String
    public let mode: TranscriptionMode
    public let modelId: String
    public let durationSeconds: TimeInterval
    public let timestamp: Date

    public init(
        id: UUID = UUID(),
        text: String,
        mode: TranscriptionMode,
        modelId: String,
        durationSeconds: TimeInterval,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.text = text
        self.mode = mode
        self.modelId = modelId
        self.durationSeconds = durationSeconds
        self.timestamp = timestamp
    }

    public var menuPreview: String {
        let singleLine = text
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if singleLine.count <= 52 {
            return singleLine
        }
        return String(singleLine.prefix(50)) + "…"
    }
}
