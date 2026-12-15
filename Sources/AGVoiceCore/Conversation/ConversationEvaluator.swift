import Foundation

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

        let styleRule: String
        switch mode {
        case .smartCleanup:
            styleRule = "Keep natural Indonesian/English phrasing, fix minor punctuation/filler leftovers, and resolve any inline self-corrections."
        case .verbatim:
            styleRule = "Keep the exact wording intact, only joining with existing draft cleanly."
        case .formal:
            styleRule = "Polish into clear, polite professional prose matching the speaker's primary language."
        }

        let vocab = customVocabulary.trimmingCharacters(in: .whitespacesAndNewlines)
        let vocabLine = vocab.isEmpty ? "" : "\nCustom vocabulary terms to preserve accurately: \(vocab)."

        return """
        You are the turn-decision engine for a hands-free voice brainstorming app.
        Combine the existing buffered draft (if any) with the newly transcribed speech below.
        \(draftSection)

        New speech transcript:
        \"\"\"
        \(newTranscript)
        \"\"\"

        Style rule: \(styleRule)\(vocabLine)

        Decide ONE action:
        - "ignore": Only filler/noise/non-message (e.g. "hmm", "oke", "eh").
        - "hold": Incomplete sentence or mid-thought pause waiting for continuation. Put the merged draft in "transcript".
        - "send": Complete question, thought, or instruction ready to send (or explicit "kirim"/"send" command). Put the final merged message in "transcript" (remove trailing command word like "kirim sekarang").

        Return ONLY a raw JSON object with NO markdown fences:
        {"transcript":"...","decision":"send|hold|ignore"}
        """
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
              let end = text.lastIndex(of: "}") ,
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

    /// Evaluates a WAV audio segment directly via Gemini REST API (fast ~0.8-1.5s, 0 cost while silent).
    /// Automatically recovers from HTTP 404 (retired/unavailable model) by discovering an active model once.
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
            let res = try await callGeminiGenerateContent(
                wavData: wavData,
                existingDraft: existingDraft,
                mode: mode,
                modelId: initialModel,
                customVocabulary: customVocabulary,
                apiKey: trimmedKey
            )
            return (res, initialModel)
        } catch GeminiLiveError.httpError(404, _) {
            // Self-heal: discover currently available generateContent models on this account and retry once
            let discovered = try await GeminiLiveClient().discoverModels(apiKey: trimmedKey)
            guard let fallback = discovered.cleanupModels.first?.modelId, fallback != initialModel else {
                throw GeminiLiveError.httpError(404, "Model '\(initialModel)' not found and no fallback model available.")
            }
            let res = try await callGeminiGenerateContent(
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

    /// Fast text-only turn-decision (~0.3-0.5s) after Gemini Live has already streamed the transcript in real time.
    public func decideOnLiveTranscript(
        newTranscript: String,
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

        let prompt = ConversationDecisionParser.buildTextDecisionPrompt(
            existingDraft: existingDraft,
            newTranscript: newTranscript,
            mode: mode,
            customVocabulary: customVocabulary
        )

        do {
            let res = try await callGeminiTextDecision(prompt: prompt, existingDraft: existingDraft, modelId: initialModel, apiKey: trimmedKey)
            return (res, initialModel)
        } catch GeminiLiveError.httpError(404, _) {
            let discovered = try await GeminiLiveClient().discoverModels(apiKey: trimmedKey)
            guard let fallback = discovered.cleanupModels.first?.modelId, fallback != initialModel else {
                throw GeminiLiveError.httpError(404, "Model '\(initialModel)' not found and no fallback model available.")
            }
            let res = try await callGeminiTextDecision(prompt: prompt, existingDraft: existingDraft, modelId: fallback, apiKey: trimmedKey)
            return (res, fallback)
        }
    }

    private func callGeminiTextDecision(
        prompt: String,
        existingDraft: String,
        modelId: String,
        apiKey: String
    ) async throws -> ConversationEvaluationResult {
        let cleanModel = GeminiLiveProtocol.stripModelsPrefix(modelId)
        var components = URLComponents(
            string: "https://generativelanguage.googleapis.com/v1beta/models/\(cleanModel):generateContent"
        )
        components?.queryItems = [URLQueryItem(name: "key", value: apiKey)]
        guard let url = components?.url else {
            throw GeminiLiveError.invalidURL
        }

        let body: [String: Any] = [
            "contents": [
                [
                    "role": "user",
                    "parts": [["text": prompt]]
                ]
            ],
            "generationConfig": [
                "temperature": 0.1,
                "responseMimeType": "application/json"
            ]
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw GeminiLiveError.connectionFailed("Invalid HTTP response")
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

    private func callGeminiGenerateContent(
        wavData: Data,
        existingDraft: String,
        mode: TranscriptionMode,
        modelId: String,
        customVocabulary: String,
        apiKey: String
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
            "generationConfig": [
                "temperature": 0.1,
                "responseMimeType": "application/json"
            ]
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
