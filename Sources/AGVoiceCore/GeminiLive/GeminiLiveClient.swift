import Foundation

public enum GeminiLiveError: LocalizedError, Sendable {
    case missingAPIKey
    case invalidURL
    case connectionFailed(String)
    case setupTimeout
    case finalizeTimeout
    case serverError(String)
    case httpError(Int, String)

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "Gemini API key not set. Add it in Settings → Setup & Engine."
        case .invalidURL:
            return "Invalid Gemini API endpoint URL."
        case .connectionFailed(let msg):
            return "Gemini Live connection failed: \(msg)"
        case .setupTimeout:
            return "Gemini Live setup timed out."
        case .finalizeTimeout:
            return "Gemini Live timed out waiting for final transcript."
        case .serverError(let msg):
            return "Gemini Live error: \(msg)"
        case .httpError(let code, let msg):
            return "Gemini API HTTP \(code): \(msg)"
        }
    }
}

public actor GeminiLiveClient {
    private let session: URLSession
    private var webSocketTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var sendLoopTask: Task<Void, Never>?

    private var audioStreamContinuation: AsyncStream<Data>.Continuation?

    private var isSetupComplete = false
    private var isTranscribeModel = true
    private var isSmartMode = false

    private var committedTranscript = ""
    private var currentInterim = ""
    private var receivedFinalThisTurn = false
    private var receivedTurnComplete = false

    private var setupContinuation: CheckedContinuation<Void, Error>?
    private var turnDoneContinuation: CheckedContinuation<Void, Never>?
    private var onTranscriptUpdate: (@Sendable (String) -> Void)?
    private var sessionError: Error?

    public init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 600
        self.session = URLSession(configuration: config)
    }

    public func discoverModels(apiKey: String) async throws -> GeminiDiscoveredModels {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw GeminiLiveError.missingAPIKey
        }

        var components = URLComponents(string: "https://generativelanguage.googleapis.com/v1beta/models")
        components?.queryItems = [
            URLQueryItem(name: "key", value: trimmedKey),
            URLQueryItem(name: "pageSize", value: "200")
        ]
        guard let url = components?.url else {
            throw GeminiLiveError.invalidURL
        }

        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse else {
            throw GeminiLiveError.connectionFailed("Invalid HTTP response.")
        }
        guard (200..<300).contains(http.statusCode) else {
            let body = extractAPIErrorMessage(from: data) ?? String(data: data, encoding: .utf8) ?? "Request failed"
            throw GeminiLiveError.httpError(http.statusCode, body)
        }

        return GeminiLiveProtocol.parseDiscoveredModels(data)
    }

    /// Starts a live transcription WebSocket session and returns a thread-safe synchronous PCM sink
    /// backed by a FIFO AsyncStream so chunks are strictly ordered and never dropped before activityEnd.
    public func beginStreamingSession(
        apiKey: String,
        modelId: String,
        mode: TranscriptionMode,
        customVocabulary: String,
        onTranscriptUpdate: @escaping @Sendable (String) -> Void
    ) throws -> AsyncStream<Data>.Continuation {
        cancelSession()

        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw GeminiLiveError.missingAPIKey
        }

        var components = URLComponents(
            string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
        )
        components?.queryItems = [URLQueryItem(name: "key", value: trimmedKey)]
        guard let url = components?.url else {
            throw GeminiLiveError.invalidURL
        }

        let isTranscribe = GeminiLiveProtocol.isTranscribeLiveModel(modelId)
        self.isTranscribeModel = isTranscribe
        self.isSmartMode = isTranscribe && (mode != .verbatim)
        self.onTranscriptUpdate = onTranscriptUpdate
        self.committedTranscript = ""
        self.currentInterim = ""
        self.receivedFinalThisTurn = false
        self.receivedTurnComplete = false
        self.isSetupComplete = false
        self.sessionError = nil

        let (stream, continuation) = AsyncStream<Data>.makeStream()
        self.audioStreamContinuation = continuation

        let task = session.webSocketTask(with: url)
        self.webSocketTask = task
        task.resume()

        // Listen immediately before sending setup
        startReceiveLoop(for: task)

        let setupJSON = try GeminiLiveProtocol.encodeSetupMessage(
            modelId: modelId,
            mode: mode,
            customVocabulary: customVocabulary,
            useManualVAD: true
        )

        // Single strictly ordered sender pipeline:
        // setup -> wait setupComplete -> activityStart -> FIFO PCM chunks -> activityEnd
        self.sendLoopTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await task.send(.string(setupJSON))
                try await self.waitForSetupComplete(timeoutSeconds: 10.0)

                let startJSON = try GeminiLiveProtocol.encodeActivityStart()
                try await task.send(.string(startJSON))

                for await pcmChunk in stream {
                    if Task.isCancelled { break }
                    if pcmChunk.isEmpty { continue }
                    let chunkJSON = try GeminiLiveProtocol.encodeAudioChunk(pcmChunk)
                    try await task.send(.string(chunkJSON))
                }

                if !Task.isCancelled {
                    // Pad 160ms of trailing silence so the acoustic model's lookahead window never clips the final syllable.
                    let trailingSilence = Data(count: 5120)
                    let padJSON = try GeminiLiveProtocol.encodeAudioChunk(trailingSilence)
                    try await task.send(.string(padJSON))

                    let endJSON = try GeminiLiveProtocol.encodeActivityEnd()
                    try await task.send(.string(endJSON))
                }
            } catch {
                await self.recordSessionError(error)
            }
        }

        return continuation
    }

    public func finishSession(
        mode: TranscriptionMode,
        cleanupModelId: String,
        customVocabulary: String,
        apiKey: String
    ) async throws -> String {
        // 1. Close audio stream so sendLoopTask flushes EVERY remaining PCM chunk and sends activityEnd
        audioStreamContinuation?.finish()
        audioStreamContinuation = nil

        if let sendTask = sendLoopTask {
            await sendTask.value
            sendLoopTask = nil
        }

        // 2. Wait for the server's finalized inputTranscription + turnComplete / generationComplete
        if sessionError == nil && webSocketTask != nil {
            await waitForTurnComplete(timeoutSeconds: 8.0)
        }

        let committed = committedTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let interim = currentInterim.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawMerged = !committed.isEmpty ? committed : interim
        let rawText = DisfluencyScrubber.clean(rawMerged, mode: mode)
        let capturedErr = sessionError
        let usedNativeSmart = isSmartMode

        cancelSession()

        if rawText.isEmpty {
            if let capturedErr {
                throw capturedErr
            }
            return ""
        }

        // Native gemini-transcribe-live-1 already performed SMART clean-up in-stream!
        // Only run optional fast Flash rewrite when Formal/Email mode is requested OR when a non-transcribe model was used for Smart Clean-up.
        let needsRESTPolish: Bool
        switch mode {
        case .verbatim:
            needsRESTPolish = false
        case .smartCleanup:
            needsRESTPolish = !usedNativeSmart
        case .formal:
            needsRESTPolish = true
        }

        guard needsRESTPolish else {
            return rawText
        }

        if let polished = try? await cleanupTextViaREST(
            rawTranscript: rawText,
            mode: mode,
            modelId: cleanupModelId,
            customVocabulary: customVocabulary,
            apiKey: apiKey
        ), !polished.isEmpty {
            return polished
        }
        return rawText
    }

    public func cancelSession() {
        audioStreamContinuation?.finish()
        audioStreamContinuation = nil

        sendLoopTask?.cancel()
        sendLoopTask = nil

        receiveTask?.cancel()
        receiveTask = nil

        if let cont = setupContinuation {
            setupContinuation = nil
            cont.resume(throwing: CancellationError())
        }
        if let cont = turnDoneContinuation {
            turnDoneContinuation = nil
            cont.resume()
        }

        webSocketTask?.cancel(with: .normalClosure, reason: nil)
        webSocketTask = nil
        isSetupComplete = false
        onTranscriptUpdate = nil
    }

    private func waitForSetupComplete(timeoutSeconds: TimeInterval) async throws {
        if isSetupComplete { return }
        if let err = sessionError { throw err }

        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
            if !Task.isCancelled {
                await self?.recordSessionError(GeminiLiveError.setupTimeout)
            }
        }
        defer { timeoutTask.cancel() }

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            if isSetupComplete {
                cont.resume()
            } else if let err = sessionError {
                cont.resume(throwing: err)
            } else {
                setupContinuation = cont
            }
        }
    }

    private func waitForTurnComplete(timeoutSeconds: TimeInterval) async {
        if receivedTurnComplete || sessionError != nil {
            return
        }

        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
            if !Task.isCancelled {
                await self?.completeTurnWait()
            }
        }
        defer { timeoutTask.cancel() }

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            if receivedTurnComplete || sessionError != nil {
                cont.resume()
            } else {
                turnDoneContinuation = cont
            }
        }
    }

    private func completeTurnWait() {
        receivedTurnComplete = true
        if let cont = turnDoneContinuation {
            turnDoneContinuation = nil
            cont.resume()
        }
    }

    private func startReceiveLoop(for task: URLSessionWebSocketTask) {
        receiveTask?.cancel()
        receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await task.receive()
                    let payloadData: Data?
                    switch message {
                    case .string(let text):
                        payloadData = Data(text.utf8)
                    case .data(let data):
                        payloadData = data
                    @unknown default:
                        payloadData = nil
                    }
                    if let payloadData {
                        await self?.handleIncomingData(payloadData)
                    }
                } catch {
                    let closeReason = task.closeReason.flatMap { String(data: $0, encoding: .utf8) }
                    let msg = closeReason?.isEmpty == false ? closeReason! : error.localizedDescription
                    await self?.handleReceiveFailure(GeminiLiveError.connectionFailed(msg))
                    break
                }
            }
        }
    }

    private func handleIncomingData(_ data: Data) {
        guard let event = GeminiLiveProtocol.parseServerMessage(data) else { return }
        switch event {
        case .setupComplete:
            isSetupComplete = true
            if let cont = setupContinuation {
                setupContinuation = nil
                cont.resume()
            }

        case .interimInputTranscription(let interimText):
            currentInterim = interimText
            emitCombinedLivePreview()

        case .finalInputTranscription(let finalText):
            receivedFinalThisTurn = true
            if isSmartMode {
                // Per official docs: SMART mode returns cumulative session transcript so far -> replace.
                committedTranscript = finalText
            } else {
                // VERBATIM / Live Agent returns segment delta -> append cleanly.
                let trimmed = finalText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    if committedTranscript.isEmpty {
                        committedTranscript = trimmed
                    } else if committedTranscript.hasSuffix(" ") || finalText.hasPrefix(" ") {
                        committedTranscript.append(finalText)
                    } else {
                        committedTranscript.append(" " + trimmed)
                    }
                }
            }
            currentInterim = ""
            emitCombinedLivePreview()

        case .turnComplete:
            completeTurnWait()

        case .error(let msg):
            recordSessionError(GeminiLiveError.serverError(msg))

        case .ignored:
            break
        }
    }

    private func emitCombinedLivePreview() {
        let base = committedTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let interim = currentInterim.trimmingCharacters(in: .whitespacesAndNewlines)
        let display: String
        if base.isEmpty {
            display = interim
        } else if interim.isEmpty {
            display = base
        } else {
            display = "\(base) \(interim)"
        }
        if !display.isEmpty {
            onTranscriptUpdate?(display)
        }
    }

    private func handleReceiveFailure(_ error: Error) {
        guard webSocketTask != nil else { return }
        // Ignore expected close errors after we already got our final transcript
        if receivedFinalThisTurn || receivedTurnComplete {
            completeTurnWait()
            return
        }
        recordSessionError(error)
    }

    private func recordSessionError(_ error: Error) {
        if sessionError == nil {
            sessionError = error
        }
        if let cont = setupContinuation {
            setupContinuation = nil
            cont.resume(throwing: error)
        }
        completeTurnWait()
    }

    private func cleanupTextViaREST(
        rawTranscript: String,
        mode: TranscriptionMode,
        modelId: String,
        customVocabulary: String,
        apiKey: String
    ) async throws -> String {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { return rawTranscript }

        let cleanModel = GeminiLiveProtocol.stripModelsPrefix(
            modelId.isEmpty ? AppSettings.defaultGeminiCleanupModelId : modelId
        )
        var components = URLComponents(
            string: "https://generativelanguage.googleapis.com/v1beta/models/\(cleanModel):generateContent"
        )
        components?.queryItems = [URLQueryItem(name: "key", value: trimmedKey)]
        guard let url = components?.url else { return rawTranscript }

        let prompt = GeminiLiveProtocol.buildTextCleanupPrompt(
            rawTranscript: rawTranscript,
            mode: mode,
            customVocabulary: customVocabulary
        )

        let bodyObj: [String: Any] = [
            "contents": [
                [
                    "role": "user",
                    "parts": [["text": prompt]]
                ]
            ],
            "generationConfig": [
                "temperature": 0.1
            ]
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: bodyObj)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            return rawTranscript
        }

        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = obj["candidates"] as? [[String: Any]],
              let first = candidates.first,
              let content = first["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else {
            return rawTranscript
        }

        let joined = parts.compactMap { $0["text"] as? String }.joined()
        return joined.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func extractAPIErrorMessage(from data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let err = obj["error"] as? [String: Any],
              let message = err["message"] as? String else {
            return nil
        }
        return message
    }
}
