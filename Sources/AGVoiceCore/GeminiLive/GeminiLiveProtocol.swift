import Foundation

public enum GeminiLiveEvent: Equatable, Sendable {
    case setupComplete
    case interimInputTranscription(String)
    case finalInputTranscription(String)
    case turnComplete
    case error(String)
    case ignored
}

public struct GeminiDiscoveredModels: Equatable, Sendable {
    public let liveModels: [ACPModelInfo]
    public let cleanupModels: [ACPModelInfo]
    public let nativeAudioModels: [ACPModelInfo]
    public let ttsModels: [ACPModelInfo]

    public init(
        liveModels: [ACPModelInfo],
        cleanupModels: [ACPModelInfo],
        nativeAudioModels: [ACPModelInfo] = [],
        ttsModels: [ACPModelInfo] = []
    ) {
        self.liveModels = liveModels
        self.cleanupModels = cleanupModels
        self.nativeAudioModels = nativeAudioModels
        self.ttsModels = ttsModels
    }
}

public enum GeminiLiveProtocol {
    public static func normalizeModelResourceName(_ modelId: String) -> String {
        let trimmed = modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("models/") {
            return trimmed
        }
        return "models/\(trimmed)"
    }

    public static func stripModelsPrefix(_ name: String) -> String {
        if name.hasPrefix("models/") {
            return String(name.dropFirst("models/".count))
        }
        return name
    }

    public static func isTranscribeLiveModel(_ modelId: String) -> Bool {
        modelId.lowercased().contains("transcribe")
    }

    public static func parseCustomVocabulary(_ raw: String) -> [String] {
        let separators = CharacterSet(charactersIn: ",;\n")
        let pieces = raw.components(separatedBy: separators)
        var terms: [String] = []
        for piece in pieces {
            let trimmed = piece.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            // Also split space-separated tokens when no commas were used
            if !raw.contains(",") && !raw.contains("\n") && !raw.contains(";") {
                let sub = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                terms.append(contentsOf: sub)
            } else {
                terms.append(trimmed)
            }
        }
        return Array(terms.prefix(1000))
    }

    public static func encodeSetupMessage(
        modelId: String,
        mode: TranscriptionMode = .smartCleanup,
        customVocabulary: String = "",
        useManualVAD: Bool = true
    ) throws -> String {
        let isTranscribe = isTranscribeLiveModel(modelId)
        let vocabTerms = parseCustomVocabulary(customVocabulary)

        var transcriptionConfig: [String: Any] = [
            "languageCodes": [] as [String]
        ]

        if isTranscribe {
            transcriptionConfig["mode"] = (mode == .verbatim) ? "VERBATIM" : "SMART"
        }

        if !vocabTerms.isEmpty {
            transcriptionConfig["customVocabulary"] = vocabTerms
        }

        var setup: [String: Any] = [
            "model": normalizeModelResourceName(modelId),
            "generationConfig": [
                "responseModalities": isTranscribe ? ["TEXT"] : ["AUDIO"]
            ],
            "inputAudioTranscription": transcriptionConfig
        ]

        if useManualVAD {
            setup["realtimeInputConfig"] = [
                "automaticActivityDetection": [
                    "disabled": true
                ]
            ]
        }

        if !isTranscribe {
            setup["systemInstruction"] = [
                "parts": [
                    [
                        "text": "You are a silent transcription listener. Remain silent and do not generate spoken responses."
                    ]
                ]
            ]
        }

        let payload: [String: Any] = ["setup": setup]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [])
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    public static func encodeActivityStart() throws -> String {
        let payload: [String: Any] = [
            "realtimeInput": [
                "activityStart": [:] as [String: Any]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [])
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    public static func encodeActivityEnd() throws -> String {
        let payload: [String: Any] = [
            "realtimeInput": [
                "activityEnd": [:] as [String: Any]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [])
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    public static func encodeAudioChunk(_ pcmData: Data) throws -> String {
        let payload: [String: Any] = [
            "realtimeInput": [
                "audio": [
                    "mimeType": "audio/pcm;rate=16000",
                    "data": pcmData.base64EncodedString()
                ]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [])
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    public static func encodeAudioStreamEnd() throws -> String {
        let payload: [String: Any] = [
            "realtimeInput": [
                "audioStreamEnd": true
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [])
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    public static func parseServerMessage(_ data: Data) -> GeminiLiveEvent? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        if let errObj = obj["error"] as? [String: Any] {
            let msg = errObj["message"] as? String ?? "Gemini Live API error"
            return .error(msg)
        }

        if obj["setupComplete"] != nil || obj["setup_complete"] != nil {
            return .setupComplete
        }

        if let serverContent = (obj["serverContent"] as? [String: Any])
            ?? (obj["server_content"] as? [String: Any]) {
            if let interim = (serverContent["interimInputTranscription"] as? [String: Any])
                ?? (serverContent["interim_input_transcription"] as? [String: Any]),
               let text = interim["text"] as? String {
                return .interimInputTranscription(text)
            }

            if let finalTrans = (serverContent["inputTranscription"] as? [String: Any])
                ?? (serverContent["input_transcription"] as? [String: Any]) {
                let text = (finalTrans["text"] as? String) ?? ""
                return .finalInputTranscription(text)
            }

            let isTurnComplete = (serverContent["turnComplete"] as? Bool) == true
                || (serverContent["turn_complete"] as? Bool) == true
                || (serverContent["generationComplete"] as? Bool) == true
                || (serverContent["generation_complete"] as? Bool) == true
            if isTurnComplete {
                return .turnComplete
            }
        }

        return .ignored
    }

    public static func parseDiscoveredModels(_ data: Data) -> GeminiDiscoveredModels {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = obj["models"] as? [[String: Any]] else {
            return GeminiDiscoveredModels(liveModels: [], cleanupModels: [])
        }

        var live: [ACPModelInfo] = []
        var cleanup: [ACPModelInfo] = []
        var nativeAudio: [ACPModelInfo] = []
        var tts: [ACPModelInfo] = []

        for m in models {
            guard let rawName = m["name"] as? String else { continue }
            let modelId = stripModelsPrefix(rawName)
            let displayName = (m["displayName"] as? String) ?? modelId
            let methods = Set(m["supportedGenerationMethods"] as? [String] ?? [])
            let lower = modelId.lowercased()

            if methods.contains("bidiGenerateContent") {
                let info = ACPModelInfo(modelId: modelId, name: "\(displayName) (\(modelId))")
                live.append(info)
                if !lower.contains("transcribe") && !lower.contains("translate") {
                    nativeAudio.append(info)
                }
            }
            if methods.contains("generateContent") {
                if lower.hasPrefix("gemini-") && lower.contains("tts") {
                    tts.append(ACPModelInfo(modelId: modelId, name: "\(displayName) (\(modelId))"))
                }
                let isGeminiTextAudioModel = lower.hasPrefix("gemini-")
                    && !lower.contains("tts")
                    && !lower.contains("image")
                    && !lower.contains("imagen")
                    && !lower.contains("veo")
                    && !lower.contains("embedding")
                    && !lower.contains("aqa")
                    && !lower.contains("transcribe")
                    && !lower.contains("live")
                    && !lower.contains("robotics")
                if isGeminiTextAudioModel {
                    cleanup.append(ACPModelInfo(modelId: modelId, name: "\(displayName) (\(modelId))"))
                }
            }
        }

        live.sort { lhs, rhs in
            livePriorityScore(lhs.modelId) > livePriorityScore(rhs.modelId)
        }
        cleanup.sort { lhs, rhs in
            cleanupPriorityScore(lhs.modelId) > cleanupPriorityScore(rhs.modelId)
        }
        nativeAudio.sort { lhs, rhs in
            nativeAudioPriorityScore(lhs.modelId) > nativeAudioPriorityScore(rhs.modelId)
        }
        tts.sort { lhs, rhs in
            ttsPriorityScore(lhs.modelId) > ttsPriorityScore(rhs.modelId)
        }

        return GeminiDiscoveredModels(
            liveModels: live,
            cleanupModels: cleanup,
            nativeAudioModels: nativeAudio,
            ttsModels: tts
        )
    }

    private static func nativeAudioPriorityScore(_ id: String) -> Int {
        let lower = id.lowercased()
        var score = 0
        if lower.contains("native-audio") { score += 100 }
        if lower.contains("gemini-4") { score += 50 }
        else if lower.contains("gemini-3") { score += 40 }
        else if lower.contains("gemini-2.5") { score += 30 }
        else if lower.contains("gemini-2.0") { score += 20 }
        if lower.contains("flash") { score += 20 }
        if lower.contains("12-2025") || lower.contains("2026") { score += 15 }
        return score
    }

    private static func ttsPriorityScore(_ id: String) -> Int {
        let lower = id.lowercased()
        var score = 0
        if lower.contains("flash-lite") { score += 90 }
        else if lower.contains("flash") { score += 100 }
        if lower.contains("gemini-4") { score += 50 }
        else if lower.contains("gemini-3") { score += 40 }
        else if lower.contains("gemini-2.5") { score += 30 }
        if lower.contains("pro") { score -= 10 }
        return score
    }

    private static func livePriorityScore(_ id: String) -> Int {
        let lower = id.lowercased()
        var score = 0
        // Dedicated live speech-to-text model ranks first
        if lower.contains("transcribe-live") { score += 120 }
        else if lower.contains("transcribe") { score += 100 }
        if lower.contains("gemini-4") { score += 50 }
        else if lower.contains("gemini-3") { score += 40 }
        else if lower.contains("gemini-2.5") { score += 30 }
        else if lower.contains("gemini-2.0") { score += 20 }
        if lower.contains("native-audio") || lower.contains("live") { score += 15 }
        if lower.contains("flash") { score += 10 }
        if lower.contains("translate") { score -= 50 }
        return score
    }

    private static func cleanupPriorityScore(_ id: String) -> Int {
        let lower = id.lowercased()
        var score = 0
        // Prioritize ultra-low-latency flash-lite models that support `minimal` thinking
        if lower.contains("3.5-flash-lite") { score += 120 }
        else if lower.contains("3.1-flash-lite") { score += 110 }
        else if lower.contains("flash-lite") { score += 100 }
        else if lower.contains("3.6-flash") { score += 90 }
        else if lower.contains("3.8-flash") { score += 80 }
        else if lower.contains("gemini-4") { score += 70 }
        else if lower.contains("gemini-3") { score += 60 }
        else if lower.contains("gemini-2.5") { score += 40 }
        if lower.contains("flash") { score += 15 }
        if lower.contains("pro") { score -= 20 }
        if lower.contains("preview") || lower.contains("exp") { score -= 5 }
        return score
    }

    public static func buildTextCleanupPrompt(
        rawTranscript: String,
        mode: TranscriptionMode,
        customVocabulary: String
    ) -> String {
        var parts: [String] = []
        switch mode {
        case .smartCleanup:
            parts.append(
                """
                Clean up this raw speech-to-text transcript. Preserve the speaker's exact language and natural Indonesian-English phrasing. Remove verbal fillers ("eee", "eh", "anu", "umm", "uh"), false starts, and repetitions. Fix punctuation, capitalization, and obvious ASR mishearings.
                """
            )
        case .formal:
            parts.append(
                """
                Rewrite this speech-to-text transcript into clear, polite, well-structured professional prose suitable for an email or formal workplace message, keeping the speaker's primary language (Indonesian or English) and complete meaning.
                """
            )
        case .verbatim:
            parts.append("Fix only basic punctuation and capitalization in this transcript without changing the words.")
        }

        let vocab = customVocabulary.trimmingCharacters(in: .whitespacesAndNewlines)
        if !vocab.isEmpty {
            parts.append("Correct spelling of these domain terms or names if referenced: \(vocab).")
        }

        parts.append("Output ONLY the final cleaned text with no quotes, preamble, or commentary.\n\nTranscript:\n\(rawTranscript)")
        return parts.joined(separator: "\n\n")
    }
}
