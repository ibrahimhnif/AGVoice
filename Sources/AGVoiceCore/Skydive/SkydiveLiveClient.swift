import Foundation

/// Full-duplex Gemini Live WebSocket client for Skydive mode (native audio + on-demand vision + tools).
public actor SkydiveLiveClient {
    private let session: URLSession
    private var webSocketTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var setupContinuation: CheckedContinuation<Void, Error>?
    private var isSetupComplete = false
    private var onEvent: (@Sendable (SkydiveServerEvent) -> Void)?

    public init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 1800
        self.session = URLSession(configuration: config)
    }

    public var isConnected: Bool {
        webSocketTask != nil && isSetupComplete
    }

    public func connect(
        apiKey: String,
        modelId: String,
        mode: SkydiveMode,
        voiceName: String,
        customVocabulary: String,
        onEvent: @escaping @Sendable (SkydiveServerEvent) -> Void
    ) async throws {
        disconnect()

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

        self.onEvent = onEvent
        self.isSetupComplete = false

        let task = session.webSocketTask(with: url)
        self.webSocketTask = task
        task.resume()

        startReceiveLoop(for: task)

        let setupJSON = try SkydiveProtocol.encodeSetupMessage(
            modelId: modelId,
            mode: mode,
            voiceName: voiceName,
            customVocabulary: customVocabulary
        )
        try await task.send(.string(setupJSON))
        try await waitForSetupComplete(timeoutSeconds: 12.0)
    }

    public func sendAudioChunk(_ pcm16k: Data) async {
        guard isSetupComplete, let task = webSocketTask, !pcm16k.isEmpty else { return }
        if let json = try? SkydiveProtocol.encodeAudioChunk(pcm16k) {
            try? await task.send(.string(json))
        }
    }

    public func sendImageFrame(_ jpegData: Data) async throws {
        guard isSetupComplete, let task = webSocketTask else {
            throw GeminiLiveError.connectionFailed("Skydive session is not connected.")
        }
        let json = try SkydiveProtocol.encodeImageFrame(jpegData)
        try await task.send(.string(json))
    }

    public func sendContextText(_ text: String, endOfTurn: Bool = false) async {
        guard isSetupComplete, let task = webSocketTask, !text.isEmpty else { return }
        if let json = try? SkydiveProtocol.encodeContextTextTurn(text, endOfTurn: endOfTurn) {
            try? await task.send(.string(json))
        }
    }

    public func sendToolResponse(id: String, name: String, response: [String: Any]) async {
        guard isSetupComplete, let task = webSocketTask else { return }
        if let json = try? SkydiveProtocol.encodeToolResponse(id: id, name: name, response: response) {
            try? await task.send(.string(json))
        }
    }

    public func disconnect() {
        receiveTask?.cancel()
        receiveTask = nil

        if let cont = setupContinuation {
            setupContinuation = nil
            cont.resume(throwing: CancellationError())
        }

        webSocketTask?.cancel(with: .normalClosure, reason: nil)
        webSocketTask = nil
        isSetupComplete = false
        onEvent = nil
    }

    private func waitForSetupComplete(timeoutSeconds: TimeInterval) async throws {
        if isSetupComplete { return }

        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
            if !Task.isCancelled {
                await self?.failSetup(GeminiLiveError.setupTimeout)
            }
        }
        defer { timeoutTask.cancel() }

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            if isSetupComplete {
                cont.resume()
            } else {
                setupContinuation = cont
            }
        }
    }

    private func failSetup(_ error: Error) {
        if let cont = setupContinuation {
            setupContinuation = nil
            cont.resume(throwing: error)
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
                    case .string(let text): payloadData = Data(text.utf8)
                    case .data(let data): payloadData = data
                    @unknown default: payloadData = nil
                    }
                    if let payloadData {
                        await self?.handleIncomingData(payloadData)
                    }
                } catch {
                    let closeReason = task.closeReason.flatMap { String(data: $0, encoding: .utf8) }
                    let msg = closeReason?.isEmpty == false ? closeReason! : error.localizedDescription
                    await self?.handleReceiveError(GeminiLiveError.connectionFailed(msg))
                    break
                }
            }
        }
    }

    private func handleIncomingData(_ data: Data) {
        let events = SkydiveProtocol.parseServerMessages(data)
        for event in events {
            switch event {
            case .setupComplete:
                isSetupComplete = true
                if let cont = setupContinuation {
                    setupContinuation = nil
                    cont.resume()
                }
                onEvent?(event)
            case .error(let msg):
                failSetup(GeminiLiveError.serverError(msg))
                onEvent?(event)
            case .ignored:
                break
            default:
                onEvent?(event)
            }
        }
    }

    private func handleReceiveError(_ error: Error) {
        guard webSocketTask != nil else { return }
        failSetup(error)
        onEvent?(.error(error.localizedDescription))
    }
}
