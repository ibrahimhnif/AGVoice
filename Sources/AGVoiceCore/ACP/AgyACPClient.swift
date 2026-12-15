import Foundation

public enum AgyACPError: LocalizedError, Sendable {
    case executableNotFound
    case processLaunchFailed(String)
    case processTerminated(String)
    case timeout
    case rpcError(String)
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .executableNotFound:
            return "Antigravity CLI (agy) not found. Install agy or set its path in Settings."
        case .processLaunchFailed(let msg):
            return "Failed to start agy acp: \(msg)"
        case .processTerminated(let details):
            return details.isEmpty ? "agy acp disconnected unexpectedly." : "agy acp exited: \(details)"
        case .timeout:
            return "Transcription timed out."
        case .rpcError(let msg):
            return "Antigravity error: \(msg)"
        case .invalidResponse:
            return "Received unexpected response from agy acp."
        }
    }
}

public enum AgyEngineStatus: Equatable, Sendable {
    case stopped
    case starting
    case ready(modelCount: Int)
    case error(String)

    public var label: String {
        switch self {
        case .stopped:
            return "Engine Stopped"
        case .starting:
            return "Starting agy acp…"
        case .ready:
            return "Ready (Antigravity ACP)"
        case .error(let msg):
            return "Error: \(msg)"
        }
    }
}

public actor AgyACPClient {
    public private(set) var availableModels: [ACPModelInfo] = []
    public private(set) var status: AgyEngineStatus = .stopped

    private var customExecutablePath: String
    private let cacheDirectory: URL

    private var process: Process?
    private var stdinHandle: FileHandle?
    private var nextRequestId: Int = 1
    private var pendingRequests: [Int: CheckedContinuation<(Data?, ACPRPCError?), Error>] = [:]
    private var streamBuffers: [String: String] = [:]
    private var stderrLines: [String] = []
    private var isInitialized = false

    private let readQueue = DispatchQueue(label: "com.agvoice.acp.stdout", qos: .userInitiated)
    private let stderrQueue = DispatchQueue(label: "com.agvoice.acp.stderr", qos: .utility)

    public init(customExecutablePath: String = "", cacheDirectory: URL? = nil) {
        self.customExecutablePath = customExecutablePath
        if let cacheDirectory {
            self.cacheDirectory = cacheDirectory
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.cacheDirectory = caches.appendingPathComponent("AGVoice", isDirectory: true)
        }
    }

    public func updateExecutablePath(_ path: String) {
        self.customExecutablePath = path
    }

    public static func resolveExecutable(customPath: String = "") -> String? {
        let fm = FileManager.default
        let trimmed = customPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, fm.isExecutableFile(atPath: trimmed) {
            return trimmed
        }

        let home = NSHomeDirectory()
        var candidates: [String] = [
            "\(home)/.local/bin/agy",
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy"
        ]

        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                candidates.append("\(dir)/agy")
            }
        }

        for candidate in candidates {
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    public func warmUp() async throws {
        try await ensureConnected()
        if availableModels.isEmpty {
            let session = try await createSession()
            self.availableModels = session.availableModels
            await closeSessionBestEffort(session.sessionId)
        }
        status = .ready(modelCount: availableModels.count)
    }

    public func restart() async throws {
        shutdown()
        try await warmUp()
    }

    public func shutdown() {
        let activeProcess = process
        process = nil
        stdinHandle = nil
        isInitialized = false
        status = .stopped

        if let activeProcess, activeProcess.isRunning {
            activeProcess.terminate()
        }

        let err = AgyACPError.processTerminated("Engine restarted.")
        let pending = pendingRequests
        pendingRequests.removeAll()
        streamBuffers.removeAll()
        for (_, cont) in pending {
            cont.resume(throwing: err)
        }
    }

    public func transcribe(
        audioData: Data,
        mimeType: String = "audio/mp4",
        mode: TranscriptionMode,
        modelId: String,
        customVocabulary: String = "",
        timeoutSeconds: TimeInterval = 35.0
    ) async throws -> String {
        let promptText = PromptBuilder.buildPrompt(mode: mode, customVocabulary: customVocabulary)
        return try await transcribeWithCustomPrompt(
            audioData: audioData,
            mimeType: mimeType,
            prompt: promptText,
            modelId: modelId,
            timeoutSeconds: timeoutSeconds
        )
    }

    public func transcribeWithCustomPrompt(
        audioData: Data,
        mimeType: String,
        prompt: String,
        modelId: String,
        timeoutSeconds: TimeInterval = 35.0
    ) async throws -> String {
        try await ensureConnected()

        let session = try await createSession()
        if !session.availableModels.isEmpty {
            self.availableModels = session.availableModels
        }

        let sessionId = session.sessionId
        streamBuffers[sessionId] = ""

        do {
            let targetModel = resolveModel(requested: modelId, session: session)
            if let targetModel, targetModel != session.currentModelId {
                _ = try await sendRequest(
                    method: "session/set_model",
                    params: [
                        "sessionId": sessionId,
                        "modelId": targetModel
                    ],
                    timeoutSeconds: 10.0
                )
            }

            let audioBase64 = audioData.base64EncodedString()

            _ = try await sendRequest(
                method: "session/prompt",
                params: [
                    "sessionId": sessionId,
                    "prompt": [
                        [
                            "type": "audio",
                            "data": audioBase64,
                            "mimeType": mimeType
                        ],
                        [
                            "type": "text",
                            "text": prompt
                        ]
                    ]
                ],
                timeoutSeconds: timeoutSeconds
            )

            let rawText = streamBuffers.removeValue(forKey: sessionId) ?? ""
            await closeSessionBestEffort(sessionId)
            status = .ready(modelCount: availableModels.count)
            return cleanOutput(rawText)
        } catch {
            streamBuffers.removeValue(forKey: sessionId)
            await closeSessionBestEffort(sessionId)
            if case AgyACPError.timeout = error {
                shutdown()
            }
            throw error
        }
    }

    private func resolveModel(requested: String, session: ACPSessionInfo) -> String? {
        let availableIds = Set(session.availableModels.map(\.modelId))
        if availableIds.isEmpty {
            return requested.isEmpty ? nil : requested
        }
        if availableIds.contains(requested) {
            return requested
        }
        if availableIds.contains(AppSettings.defaultModelId) {
            return AppSettings.defaultModelId
        }
        if let fastFallback = session.availableModels.first(where: { $0.modelId.hasSuffix("-low") }) {
            return fastFallback.modelId
        }
        return session.currentModelId
    }

    private func cleanOutput(_ text: String) -> String {
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip accidental surrounding quotes only if the entire string is wrapped in matching double quotes
        if result.count >= 2 && result.hasPrefix("\"") && result.hasSuffix("\"") {
            let inner = String(result.dropFirst().dropLast())
            if !inner.contains("\"") {
                result = inner.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return result
    }

    private func ensureConnected() async throws {
        if let process, process.isRunning, isInitialized {
            return
        }

        shutdown()
        status = .starting

        guard let execPath = Self.resolveExecutable(customPath: customExecutablePath) else {
            let err = AgyACPError.executableNotFound
            status = .error(err.localizedDescription)
            throw err
        }

        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: execPath)
        proc.arguments = ["acp", "--include-default-customizations=false", "--disable-telemetry"]
        proc.currentDirectoryURL = cacheDirectory

        var env = ProcessInfo.processInfo.environment
        let home = NSHomeDirectory()
        let extraPaths = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        let currentPath = env["PATH"] ?? ""
        env["PATH"] = (extraPaths + (currentPath.isEmpty ? [] : [currentPath])).joined(separator: ":")
        proc.environment = env

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        do {
            try proc.run()
        } catch {
            let err = AgyACPError.processLaunchFailed(error.localizedDescription)
            status = .error(err.localizedDescription)
            throw err
        }

        self.process = proc
        self.stdinHandle = stdinPipe.fileHandleForWriting
        self.stderrLines.removeAll()

        startReadingStdout(stdoutPipe.fileHandleForReading)
        startReadingStderr(stderrPipe.fileHandleForReading)

        do {
            _ = try await sendRequest(
                method: "initialize",
                params: [
                    "protocolVersion": 1,
                    "clientCapabilities": [:],
                    "clientInfo": [
                        "name": "AGVoice",
                        "version": "1.0.0"
                    ]
                ],
                timeoutSeconds: 15.0
            )
            self.isInitialized = true
            self.status = .ready(modelCount: availableModels.count)
        } catch {
            shutdown()
            status = .error(error.localizedDescription)
            throw error
        }
    }

    private func createSession() async throws -> ACPSessionInfo {
        let data = try await sendRequest(
            method: "session/new",
            params: [
                "cwd": cacheDirectory.path,
                "mcpServers": []
            ],
            timeoutSeconds: 15.0
        )
        guard let data, let info = ACPProtocolParser.parseSessionNewResult(data) else {
            throw AgyACPError.invalidResponse
        }
        return info
    }

    private func closeSessionBestEffort(_ sessionId: String) async {
        guard process?.isRunning == true, isInitialized else { return }
        _ = try? await sendRequest(
            method: "session/close",
            params: ["sessionId": sessionId],
            timeoutSeconds: 5.0
        )
    }

    private func sendRequest(
        method: String,
        params: [String: Any],
        timeoutSeconds: TimeInterval
    ) async throws -> Data? {
        guard let stdinHandle else {
            throw AgyACPError.processTerminated("Not connected.")
        }

        let requestId = nextRequestId
        nextRequestId += 1

        let encoded = try ACPProtocolParser.encodeRequest(id: requestId, method: method, params: params)

        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
            if !Task.isCancelled {
                await self?.failPendingRequest(id: requestId, error: AgyACPError.timeout)
            }
        }
        defer { timeoutTask.cancel() }

        let (resultData, rpcError) = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<(Data?, ACPRPCError?), Error>) in
            pendingRequests[requestId] = cont
            do {
                try stdinHandle.write(contentsOf: encoded)
            } catch {
                pendingRequests.removeValue(forKey: requestId)
                cont.resume(throwing: AgyACPError.processTerminated(error.localizedDescription))
            }
        }

        if let rpcError {
            throw AgyACPError.rpcError(rpcError.message)
        }
        return resultData
    }

    private func failPendingRequest(id: Int, error: Error) {
        if let cont = pendingRequests.removeValue(forKey: id) {
            cont.resume(throwing: error)
        }
    }

    private nonisolated func startReadingStdout(_ handle: FileHandle) {
        readQueue.async { [weak self] in
            var buffer = Data()
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty {
                    break
                }
                buffer.append(chunk)
                while let newlineIndex = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer.subdata(in: buffer.startIndex..<newlineIndex)
                    buffer.removeSubrange(buffer.startIndex...newlineIndex)
                    if !lineData.isEmpty {
                        Task {
                            await self?.handleStdoutLine(lineData)
                        }
                    }
                }
            }
            Task {
                await self?.handleStdoutEOF()
            }
        }
    }

    private nonisolated func startReadingStderr(_ handle: FileHandle) {
        stderrQueue.async { [weak self] in
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                if let str = String(data: chunk, encoding: .utf8) {
                    Task {
                        await self?.appendStderr(str)
                    }
                }
            }
        }
    }

    private func appendStderr(_ text: String) {
        let lines = text.split(separator: "\n").map(String.init)
        stderrLines.append(contentsOf: lines)
        if stderrLines.count > 20 {
            stderrLines.removeFirst(stderrLines.count - 20)
        }
    }

    private func handleStdoutLine(_ lineData: Data) {
        guard let message = ACPProtocolParser.parseLine(lineData) else { return }
        switch message {
        case .response(let id, let resultJSON, let error):
            if let cont = pendingRequests.removeValue(forKey: id) {
                cont.resume(returning: (resultJSON, error))
            }
        case .textChunk(let sessionId, let text):
            if streamBuffers[sessionId] != nil {
                streamBuffers[sessionId, default: ""].append(text)
            }
        case .otherNotification:
            break
        }
    }

    private func handleStdoutEOF() {
        let hadProcess = process != nil
        process = nil
        stdinHandle = nil
        isInitialized = false

        let details = stderrLines.suffix(3).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        let err = AgyACPError.processTerminated(details)
        if hadProcess {
            status = .error(err.localizedDescription)
        }

        let pending = pendingRequests
        pendingRequests.removeAll()
        for (_, cont) in pending {
            cont.resume(throwing: err)
        }
    }
}
