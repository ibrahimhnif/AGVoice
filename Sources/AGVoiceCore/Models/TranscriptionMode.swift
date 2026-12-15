import Foundation

public enum TranscriptionMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case smartCleanup = "smart_cleanup"
    case verbatim = "verbatim"
    case formal = "formal"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .smartCleanup:
            return "Smart Clean-up"
        case .verbatim:
            return "Verbatim"
        case .formal:
            return "Formal / Email"
        }
    }

    public var shortBadge: String {
        switch self {
        case .smartCleanup:
            return "Clean-up"
        case .verbatim:
            return "Verbatim"
        case .formal:
            return "Formal"
        }
    }

    public var summary: String {
        switch self {
        case .smartCleanup:
            return "Hapus filler (eee/anu), rapikan tanda baca, tetap natural campur Indo-Inggris"
        case .verbatim:
            return "Transkrip apa adanya sesuai ucapan"
        case .formal:
            return "Rapikan menjadi bahasa profesional untuk email atau pesan formal"
        }
    }
}
