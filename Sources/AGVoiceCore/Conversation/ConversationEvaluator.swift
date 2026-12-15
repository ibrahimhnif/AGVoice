import Foundation

public enum ConversationFastPath {
    private static let fillerWords: Set<String> = [
        "hmm", "hm", "hmmm", "eh", "ee", "eee", "eeee", "uh", "um", "umm", "ummm",
        "ah", "ahh", "oh", "ohh", "anu", "oke", "ok", "okay", "ya", "yah", "yap", "yup",
        "sip", "nah", "heh", "huh", "emm", "em"
    ]

    private static let trailingIncompleteWords: Set<String> = [
        // Indonesian connectors & mid-thought pauses
        "terus", "trus", "jadi", "tapi", "tetapi", "karena", "karna", "soalnya",
        "yang", "dan", "atau", "kalau", "kalo", "misal", "misalnya", "kayak",
        "kayaknya", "seperti", "untuk", "buat", "supaya", "biar", "bentar",
        "sebentar", "tunggu", "eh", "anu", "nah", "dengan", "dari", "ke", "di",
        // English connectors & mid-thought pauses
        "and", "but", "or", "so", "because", "if", "when", "while", "that",
        "which", "like", "wait", "um", "uh", "with", "for", "to"
    ]

    private static let explicitSendSuffixes: [String] = [
        "kirim sekarang", "kirim aja", "send now", "send it"
    ]

    public static func merge(existingDraft: String, newTranscript: String) -> String {
        let a = existingDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = newTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        return "\(a) \(b)"
    }

    /// Zero-latency local classifier for unmistakable ignore / hold / explicit-send cases.
    /// Returns `nil` when ambiguous so the ultra-fast 1-token LLM classifier can decide.
    public static func evaluate(
        newTranscript: String,
        existingDraft: String,
        mode: TranscriptionMode
    ) -> ConversationEvaluationResult? {
        let trimmedNew = newTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedNew.isEmpty else {
            return ConversationEvaluationResult(transcript: existingDraft, decision: .ignore)
        }

        // Formal mode always runs through LLM so it can rewrite into formal prose.
        if mode == .formal {
            return nil
        }

        let words = normalizedWords(trimmedNew)
        if words.isEmpty || (words.count <= 2 && words.allSatisfy { fillerWords.contains($0) }) {
            return ConversationEvaluationResult(transcript: existingDraft, decision: .ignore)
        }

        // Explicit send voice command at the end -> strip cue and send immediately
        let lowerNoTrailingPunct = trimmedNew
            .lowercased()
            .trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines))
        for suffix in explicitSendSuffixes {
            if lowerNoTrailingPunct == suffix {
                let draft = existingDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                return draft.isEmpty
                    ? ConversationEvaluationResult(transcript: "", decision: .ignore)
                    : ConversationEvaluationResult(transcript: draft, decision: .send)
            }
            if lowerNoTrailingPunct.hasSuffix(" " + suffix) {
                let strippedNew = stripTrailingSuffix(trimmedNew, suffix: suffix)
                let merged = merge(existingDraft: existingDraft, newTranscript: strippedNew)
                return ConversationEvaluationResult(transcript: merged, decision: .send)
            }
        }

        let merged = merge(existingDraft: existingDraft, newTranscript: trimmedNew)

        // Trailing punctuation that clearly signals an unfinished clause
        if trimmedNew.hasSuffix("...") || trimmedNew.hasSuffix("…")
            || trimmedNew.hasSuffix(",") || trimmedNew.hasSuffix(":") || trimmedNew.hasSuffix("-") {
            return ConversationEvaluationResult(transcript: merged, decision: .hold)
        }

        // Trailing conjunction / connector word signals mid-thought pause
        if let lastWord = words.last, trailingIncompleteWords.contains(lastWord) {
            return ConversationEvaluationResult(transcript: merged, decision: .hold)
        }

        return nil
    }

    private static func normalizedWords(_ text: String) -> [String] {
        let cleaned = text.lowercased().unicodeScalars.map { scalar -> Character in
            CharacterSet.alphanumerics.contains(scalar) ? Character(scalar) : " "
        }
        return String(cleaned).split(whereSeparator: { $0.isWhitespace }).map(String.init)
    }

    private static func stripTrailingSuffix(_ text: String, suffix: String) -> String {
        let trimmed = text.trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines))
        guard trimmed.lowercased().hasSuffix(suffix),
              trimmed.count > suffix.count else {
            return text
        }
        let endIdx = trimmed.index(trimmed.endIndex, offsetBy: -suffix.count)
        return String(trimmed[..<endIdx]).trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines))
    }
}

public enum ConversationDecisionParser {
    public static func buildEvaluationPrompt(
        existingDraft: String,
        mode: TranscriptionMode,
        customVocabulary: String
    ) -> String {
        let trimmedDraft = existingDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let draftSection = trimmedDraft.isEmpty
            ? "Existing buffered draft: (none)"
            : "Existing buffered draft from speaker's previous unfinished thought:\n\"\"\"\n\(trimmedDraft)\n\"\"\""

        let styleRule: String
        switch mode {
        case .smartCleanup:
            styleRule = "Clean up verbal fillers (eee, anu, umm, uh), fix punctuation and capitalization, resolve self-corrections, and preserve natural Indonesian/English phrasing."
        case .verbatim:
            styleRule = "Keep wording faithful to what was spoken with clean punctuation."
        case .formal:
            styleRule = "Polish into clear, polite professional prose matching the speaker's primary language."
        }

        let vocab = customVocabulary.trimmingCharacters(in: .whitespacesAndNewlines)
        let vocabLine = vocab.isEmpty ? "" : "\nCustom vocabulary terms to spell accurately if spoken: \(vocab)."

        return """
        You are the turn-decision and transcription engine for a hands-free voice brainstorming app.
        Listen to the attached audio segment and combine it smoothly with the existing buffered draft (if any).
        \(draftSection)

        Formatting rule: \(styleRule)\(vocabLine)

        Decide ONE action for the combined message:
        - "ignore": The audio is only background noise, coughing, silence, a brief filler ("hmm", "oke"), or clearly not an intended message. Keep transcript empty (or unchanged).
        - "hold": The speaker paused mid-thought or left the sentence hanging (e.g., trailing "terus...", "jadi nanti...", "bentar gue cek..."), so wait for them to continue before sending. Put the combined clean draft so far in "transcript".
        - "send": The speaker completed a clear question, idea, instruction, or prompt ready to send to the chat app (or explicitly said "kirim"/"send"). Put the complete merged message in "transcript" (strip any trailing command word like "kirim sekarang").

        Strict output format:
        Return ONLY a single raw JSON object with NO markdown fences, NO preamble, and NO tool calls:
        {"transcript":"...","decision":"send|hold|ignore"}
        """
    }

    public static func buildFastOneTokenDecisionPrompt(combinedText: String) -> String {
        """
        Classify whether this spoken chat message (Indonesian/English) is ready to send to an AI chat, or if the speaker paused mid-thought.
        Reply with ONLY ONE WORD:
        - SEND (complete question, request, statement, or brainstorm thought ready to submit)
        - HOLD (incomplete sentence, trailing pause, speaker clearly not finished yet)
        - IGNORE (meaningless noise, brief filler, or accidental aside)

        Message: "\(combinedText)"
        """
    }

    public static func buildTextDecisionPrompt(
        existingDraft: String,
        newTranscript: String,
        mode: TranscriptionMode,
        customVocabulary: String
    ) -> String {
        let trimmedDraft = existingDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let draftSection = trimmedDraft.isEmpty
            ? "Existing buffered draft: (none)"
            : "Existing buffered draft:\n\"\"\"\n\(trimmedDraft)\n\"\"\""

        let vocab = customVocabulary.trimmingCharacters(in: .whitespacesAndNewlines)
        let vocabLine = vocab.isEmpty ? "" : "\nCustom vocabulary terms to preserve accurately: \(vocab)."

        return """
        Combine the existing buffered draft (if any) with the newly transcribed speech and polish into clear, polite professional prose matching the speaker's primary language.\(vocabLine)
        \(draftSection)

        New speech transcript:
        \"\"\"
        \(newTranscript)
        \"\"\"

        Decide ONE action:
        - "ignore": Only filler/noise/non-message.
        - "hold": Incomplete sentence or mid-thought pause waiting for continuation. Put merged draft in "transcript".
        - "send": Complete thought ready to send. Put polished message in "transcript".

        Return ONLY a raw JSON object with NO markdown fences:
        {"transcript":"...","decision":"send|hold|ignore"}
        """
    }

    public static func parseOneTokenDecision(_ rawOutput: String) -> ConversationDecision {
        let token = rawOutput
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
        if token.contains("IGNORE") { return .ignore }
        if token.contains("HOLD") { return .hold }
        return .send
    }

    public static func parse(_ rawOutput: String, existingDraft: String = "") -> ConversationEvaluationResult {
        let trimmed = rawOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ConversationEvaluationResult(transcript: existingDraft, decision: .ignore)
        }

        let candidateJSON = extractJSONObject(from: trimmed) ?? trimmed
        if let data = candidateJSON.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let transcript = (obj["transcript"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rawDecision = (obj["decision"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased() ?? "send"
            let decision = ConversationDecision(rawValue: rawDecision) ?? .send
            return ConversationEvaluationResult(transcript: transcript, decision: decision)
        }

        // Graceful fallback if model returned plain text instead of JSON
        let merged = existingDraft.isEmpty ? trimmed : "\(existingDraft) \(trimmed)"
        return ConversationEvaluationResult(transcript: merged, decision: .send)
    }

    private static func extractJSONObject(from text: String) -> String? {
        guard let start = text.firstIndex(of: "{"),
              let end = text.lastIndex(of: "}"),
              start < end else {
            return nil
        }
        return String(text[start...end])
    }
}

public actor ConversationEvaluator {
    private let session: URLSession

    public init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 25
        self.session = URLSession(configuration: config)
    }

    /// Evaluates a WAV audio segment using Antigravity ACP (Rp 0 extra cost, uses Ultra subscription).
    public func evaluateWithACP(
        client: AgyACPClient,
        wavData: Data,
        existingDraft: String,
        mode: TranscriptionMode,
        modelId: String,
        customVocabulary: String
    ) async throws -> ConversationEvaluationResult {
        let prompt = ConversationDecisionParser.buildEvaluationPrompt(
            existingDraft: existingDraft,
            mode: mode,
            customVocabulary: customVocabulary
        )

        let raw = try await client.transcribeWithCustomPrompt(
            audioData: wavData,
            mimeType: "audio/wav",
            prompt: prompt,
            modelId: modelId,
            timeoutSeconds: 30.0
        )

        return ConversationDecisionParser.parse(raw, existingDraft: existingDraft)
    }

    /// Evaluates a WAV audio segment directly via Gemini REST API (fallback when live transcript wasn't produced).
    public func evaluateWithGeminiREST(
        wavData: Data,
        existingDraft: String,
        mode: TranscriptionMode,
        modelId: String,
        customVocabulary: String,
        apiKey: String
    ) async throws -> (result: ConversationEvaluationResult, resolvedModelId: String) {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw GeminiLiveError.missingAPIKey
        }

        let initialModel = GeminiLiveProtocol.stripModelsPrefix(
            modelId.isEmpty ? AppSettings.defaultGeminiCleanupModelId : modelId
        )

        do {
            let res = try await callGeminiAudioGenerateContent(
                wavData: wavData,
                existingDraft: existingDraft,
                mode: mode,
                modelId: initialModel,
                customVocabulary: customVocabulary,
                apiKey: trimmedKey
            )
            return (res, initialModel)
        } catch GeminiLiveError.httpError(404, _) {
            let discovered = try await GeminiLiveClient().discoverModels(apiKey: trimmedKey)
            guard let fallback = discovered.cleanupModels.first?.modelId, fallback != initialModel else {
                throw GeminiLiveError.httpError(404, "Model '\(initialModel)' not found and no fallback model available.")
            }
            let res = try await callGeminiAudioGenerateContent(
                wavData: wavData,
                existingDraft: existingDraft,
                mode: mode,
                modelId: fallback,
                customVocabulary: customVocabulary,
                apiKey: trimmedKey
            )
            return (res, fallback)
        }
    }

    /// Ultra-fast turn decision on an already-transcribed live transcript:
    /// 1) 0ms local heuristic fast-path for obvious fillers, trailing connectors, or explicit "kirim/send" cues.
    /// 2) ~200-350ms 1-token classifier (`thinkingLevel: MINIMAL`, `maxOutputTokens: 8`) without re-generating the transcript!
    /// 3) Formal mode only: fast minimal-thinking JSON rewrite.
    public func decideOnLiveTranscript(
        newTranscript: String,
        existingDraft: String,
        mode: TranscriptionMode,
        modelId: String,
        customVocabulary: String,
        apiKey: String
    ) async throws -> (result: ConversationEvaluationResult, resolvedModelId: String) {
        let initialModel = GeminiLiveProtocol.stripModelsPrefix(
            modelId.isEmpty ? AppSettings.defaultGeminiCleanupModelId : modelId
        )

        // Tier 1: 0ms local fast-path (no network call at all!)
        let scrubbedNew = DisfluencyScrubber.clean(newTranscript, mode: mode)
        if let instant = ConversationFastPath.evaluate(
            newTranscript: scrubbedNew,
            existingDraft: existingDraft,
            mode: mode
        ) {
            let cleanedResult = ConversationEvaluationResult(
                transcript: DisfluencyScrubber.clean(instant.transcript, mode: mode),
                decision: instant.decision
            )
            return (cleanedResult, initialModel)
        }

        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw GeminiLiveError.missingAPIKey
        }

        let combined = DisfluencyScrubber.clean(
            ConversationFastPath.merge(existingDraft: existingDraft, newTranscript: scrubbedNew),
            mode: mode
        )

        // Tier 2: Ultra-fast 1-token decision for Smart Clean-up & Verbatim (never regenerates transcript)
        if mode != .formal {
            let prompt = ConversationDecisionParser.buildFastOneTokenDecisionPrompt(combinedText: combined)
            do {
                let raw = try await callGeminiFastText(
                    prompt: prompt,
                    modelId: initialModel,
                    apiKey: trimmedKey,
                    maxOutputTokens: 64,
                    jsonOutput: false
                )
                let decision = ConversationDecisionParser.parseOneTokenDecision(raw)
                let finalTranscript = (decision == .ignore) ? existingDraft : combined
                return (ConversationEvaluationResult(transcript: finalTranscript, decision: decision), initialModel)
            } catch GeminiLiveError.httpError(404, _) {
                let discovered = try await GeminiLiveClient().discoverModels(apiKey: trimmedKey)
                guard let fallback = discovered.cleanupModels.first?.modelId, fallback != initialModel else {
                    return (ConversationEvaluationResult(transcript: combined, decision: .send), initialModel)
                }
                let raw = try await callGeminiFastText(
                    prompt: prompt,
                    modelId: fallback,
                    apiKey: trimmedKey,
                    maxOutputTokens: 64,
                    jsonOutput: false
                )
                let decision = ConversationDecisionParser.parseOneTokenDecision(raw)
                let finalTranscript = (decision == .ignore) ? existingDraft : combined
                return (ConversationEvaluationResult(transcript: finalTranscript, decision: decision), fallback)
            }
        }

        // Formal mode: minimal-thinking rewrite + decision
        let formalPrompt = ConversationDecisionParser.buildTextDecisionPrompt(
            existingDraft: existingDraft,
            newTranscript: newTranscript,
            mode: mode,
            customVocabulary: customVocabulary
        )

        do {
            let raw = try await callGeminiFastText(
                prompt: formalPrompt,
                modelId: initialModel,
                apiKey: trimmedKey,
                maxOutputTokens: 512,
                jsonOutput: true
            )
            return (ConversationDecisionParser.parse(raw, existingDraft: existingDraft), initialModel)
        } catch GeminiLiveError.httpError(404, _) {
            let discovered = try await GeminiLiveClient().discoverModels(apiKey: trimmedKey)
            guard let fallback = discovered.cleanupModels.first?.modelId, fallback != initialModel else {
                return (ConversationEvaluationResult(transcript: combined, decision: .send), initialModel)
            }
            let raw = try await callGeminiFastText(
                prompt: formalPrompt,
                modelId: fallback,
                apiKey: trimmedKey,
                maxOutputTokens: 512,
                jsonOutput: true
            )
            return (ConversationDecisionParser.parse(raw, existingDraft: existingDraft), fallback)
        }
    }

    public static func thinkingConfig(for modelId: String) -> [String: Any]? {
        let lower = modelId.lowercased()
        // Per official Gemini Thinking docs (aistudio.google.com/docs/thinking):
        // - `minimal` is supported on flash-lite (3.5 / 3.1), 3.6-flash, and 3-flash-preview.
        // - `gemini-3.8-flash` and Gemini 4 models support `low` as their lowest level (NOT `minimal`).
        if lower.contains("3.5-flash-lite") || lower.contains("3.1-flash-lite")
            || lower.contains("3.6-flash") || lower.contains("3-flash-preview") {
            return ["thinkingLevel": "MINIMAL"]
        }
        if lower.contains("gemini-3") || lower.contains("gemini-4") {
            return ["thinkingLevel": "LOW"]
        }
        if lower.contains("gemini-2.5-flash-lite") {
            return ["thinkingLevel": "LOW"]
        }
        if lower.contains("gemini-2.5") {
            return ["thinkingBudget": 0]
        }
        return nil
    }

    private func callGeminiFastText(
        prompt: String,
        modelId: String,
        apiKey: String,
        maxOutputTokens: Int,
        jsonOutput: Bool,
        includeThinkingConfig: Bool = true
    ) async throws -> String {
        let cleanModel = GeminiLiveProtocol.stripModelsPrefix(modelId)
        var components = URLComponents(
            string: "https://generativelanguage.googleapis.com/v1beta/models/\(cleanModel):generateContent"
        )
        components?.queryItems = [URLQueryItem(name: "key", value: apiKey)]
        guard let url = components?.url else {
            throw GeminiLiveError.invalidURL
        }

        var genConfig: [String: Any] = [
            "temperature": 0.0,
            "maxOutputTokens": maxOutputTokens
        ]
        if jsonOutput {
            genConfig["responseMimeType"] = "application/json"
        }
        if includeThinkingConfig, let tc = Self.thinkingConfig(for: cleanModel) {
            genConfig["thinkingConfig"] = tc
        }

        let body: [String: Any] = [
            "contents": [
                [
                    "role": "user",
                    "parts": [["text": prompt]]
                ]
            ],
            "generationConfig": genConfig
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 12
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw GeminiLiveError.connectionFailed("Invalid HTTP response")
        }

        // If a model rejects thinkingConfig with HTTP 400, gracefully retry once without it
        if http.statusCode == 400 && includeThinkingConfig {
            return try await callGeminiFastText(
                prompt: prompt,
                modelId: cleanModel,
                apiKey: apiKey,
                maxOutputTokens: maxOutputTokens,
                jsonOutput: jsonOutput,
                includeThinkingConfig: false
            )
        }

        guard (200..<300).contains(http.statusCode) else {
            let cleanErr = extractErrorMessage(from: data) ?? "Model \(cleanModel) error"
            throw GeminiLiveError.httpError(http.statusCode, cleanErr)
        }

        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = obj["candidates"] as? [[String: Any]],
              let first = candidates.first,
              let content = first["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else {
            return ""
        }

        return parts.compactMap { $0["text"] as? String }.joined()
    }

    private func callGeminiAudioGenerateContent(
        wavData: Data,
        existingDraft: String,
        mode: TranscriptionMode,
        modelId: String,
        customVocabulary: String,
        apiKey: String,
        includeThinkingConfig: Bool = true
    ) async throws -> ConversationEvaluationResult {
        let cleanModel = GeminiLiveProtocol.stripModelsPrefix(modelId)
        var components = URLComponents(
            string: "https://generativelanguage.googleapis.com/v1beta/models/\(cleanModel):generateContent"
        )
        components?.queryItems = [URLQueryItem(name: "key", value: apiKey)]
        guard let url = components?.url else {
            throw GeminiLiveError.invalidURL
        }

        let prompt = ConversationDecisionParser.buildEvaluationPrompt(
            existingDraft: existingDraft,
            mode: mode,
            customVocabulary: customVocabulary
        )

        var genConfig: [String: Any] = [
            "temperature": 0.1,
            "responseMimeType": "application/json"
        ]
        if includeThinkingConfig, let tc = Self.thinkingConfig(for: cleanModel) {
            genConfig["thinkingConfig"] = tc
        }

        let body: [String: Any] = [
            "contents": [
                [
                    "role": "user",
                    "parts": [
                        [
                            "inline_data": [
                                "mime_type": "audio/wav",
                                "data": wavData.base64EncodedString()
                            ]
                        ],
                        [
                            "text": prompt
                        ]
                    ]
                ]
            ],
            "generationConfig": genConfig
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw GeminiLiveError.connectionFailed("Invalid HTTP response")
        }
        if http.statusCode == 400 && includeThinkingConfig {
            return try await callGeminiAudioGenerateContent(
                wavData: wavData,
                existingDraft: existingDraft,
                mode: mode,
                modelId: cleanModel,
                customVocabulary: customVocabulary,
                apiKey: apiKey,
                includeThinkingConfig: false
            )
        }
        guard (200..<300).contains(http.statusCode) else {
            let cleanErr = extractErrorMessage(from: data) ?? "Model \(cleanModel) error"
            throw GeminiLiveError.httpError(http.statusCode, cleanErr)
        }

        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = obj["candidates"] as? [[String: Any]],
              let first = candidates.first,
              let content = first["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else {
            return ConversationEvaluationResult(transcript: existingDraft, decision: .ignore)
        }

        let text = parts.compactMap { $0["text"] as? String }.joined()
        return ConversationDecisionParser.parse(text, existingDraft: existingDraft)
    }

    private func extractErrorMessage(from data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let err = obj["error"] as? [String: Any],
              let msg = err["message"] as? String else {
            return nil
        }
        return msg
    }
}
