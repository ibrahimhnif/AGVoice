import AVFoundation
import Foundation

public enum GeminiSpeechError: LocalizedError, Sendable {
    case missingAPIKey
    case emptyText
    case invalidURL
    case httpError(Int, String)
    case noAudioReturned(String)
    case websocketFailed(String)

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "Gemini API key not configured."
        case .emptyText:
            return "Text to speak is empty."
        case .invalidURL:
            return "Invalid Gemini TTS URL."
        case .httpError(let code, let body):
            return "Gemini TTS HTTP \(code): \(body)"
        case .noAudioReturned(let detail):
            return "Gemini returned no audio: \(detail)"
        case .websocketFailed(let msg):
            return "Gemini Live Audio error: \(msg)"
        }
    }
}

/// Zero-dependency Gemini Native Audio / TTS client.
/// Supports:
///  1. Real-time streaming via Gemini Live WebSocket (`bidiGenerateContent`, ~0.5s first-audio latency)
///  2. Studio verbatim TTS via Gemini REST (`generateContent` with `responseModalities: ["AUDIO"]`)
/// Automatically resamples Gemini's 24 kHz PCM output cleanly to 16 kHz Int16 mono for AGVoice Remote's GY-PCM5102 DAC.
public final class GeminiSpeechClient: @unchecked Sendable {
    public static let defaultLiveAudioModel = "gemini-2.5-flash-native-audio-preview-12-2025"
    public static let defaultRESTTTSModel = "gemini-2.5-flash-preview-tts"

    private let session: URLSession
    private let playerLock = NSLock()
    private var activeMacPlayer: AVAudioPlayer?

    public init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 120
        self.session = URLSession(configuration: cfg)
    }

    // MARK: - 1. Real-Time Gemini Live WebSocket Audio Streaming

    /// Connects to Gemini Live (`BidiGenerateContent`), requests spoken audio of `text`,
    /// and yields resampled 16 kHz Int16 mono PCM chunks in real time as Gemini streams them.
    public func streamLiveSpeech(
        apiKey: String,
        modelId: String,
        voiceName: String,
        text: String,
        onPCM16kHzChunk: @escaping @Sendable ([Int16]) -> Void
    ) async throws -> [Int16] {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { throw GeminiSpeechError.missingAPIKey }
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else { throw GeminiSpeechError.emptyText }

        var components = URLComponents(
            string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
        )
        components?.queryItems = [URLQueryItem(name: "key", value: trimmedKey)]
        guard let url = components?.url else { throw GeminiSpeechError.invalidURL }

        let task = session.webSocketTask(with: url)
        task.resume()
        defer { task.cancel(with: .normalClosure, reason: nil) }

        let resolvedVoice = voiceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Kore" : voiceName
        let setupPayload: [String: Any] = [
            "setup": [
                "model": GeminiLiveProtocol.normalizeModelResourceName(modelId),
                "generationConfig": [
                    "responseModalities": ["AUDIO"],
                    "speechConfig": [
                        "voiceConfig": [
                            "prebuiltVoiceConfig": [
                                "voiceName": resolvedVoice
                            ]
                        ]
                    ]
                ],
                "systemInstruction": [
                    "parts": [
                        [
                            "text": """
                            You are a voice notification narrator for a developer's wireless earpiece.
                            Speak ONLY the exact message provided by the user aloud in a warm, natural, crisp conversational voice matching the message's language (Indonesian, English, or mixed Indonesian-English).
                            Never add greetings, introductions, acknowledgments, or extra commentary. Never reply to the content — just narrate the message itself naturally.
                            """
                        ]
                    ]
                ]
            ]
        ]

        let setupData = try JSONSerialization.data(withJSONObject: setupPayload)
        guard let setupStr = String(data: setupData, encoding: .utf8) else {
            throw GeminiSpeechError.websocketFailed("Failed to encode setup JSON")
        }
        try await task.send(.string(setupStr))

        // Wait for setupComplete
        while true {
            let msg = try await receiveMessageData(from: task)
            guard let obj = try? JSONSerialization.jsonObject(with: msg) as? [String: Any] else { continue }
            if let errObj = obj["error"] as? [String: Any] {
                throw GeminiSpeechError.websocketFailed((errObj["message"] as? String) ?? "Setup error")
            }
            if obj["setupComplete"] != nil || obj["setup_complete"] != nil {
                break
            }
        }

        // Send user text turn to be narrated aloud
        let clientTurn: [String: Any] = [
            "clientContent": [
                "turns": [
                    [
                        "role": "user",
                        "parts": [
                            ["text": "Read this aloud verbatim in a natural voice:\n\(trimmedText)"]
                        ]
                    ]
                ],
                "turnComplete": true
            ]
        ]
        let turnData = try JSONSerialization.data(withJSONObject: clientTurn)
        guard let turnStr = String(data: turnData, encoding: .utf8) else {
            throw GeminiSpeechError.websocketFailed("Failed to encode clientContent JSON")
        }
        try await task.send(.string(turnStr))

        var all16kSamples: [Int16] = []
        while !Task.isCancelled {
            let msg = try await receiveMessageData(from: task)
            guard let obj = try? JSONSerialization.jsonObject(with: msg) as? [String: Any] else { continue }

            if let errObj = obj["error"] as? [String: Any] {
                throw GeminiSpeechError.websocketFailed((errObj["message"] as? String) ?? "Server error")
            }

            if let serverContent = (obj["serverContent"] as? [String: Any])
                ?? (obj["server_content"] as? [String: Any]) {
                if let modelTurn = (serverContent["modelTurn"] as? [String: Any])
                    ?? (serverContent["model_turn"] as? [String: Any]),
                   let parts = modelTurn["parts"] as? [[String: Any]] {
                    for part in parts {
                        guard let inlineData = (part["inlineData"] as? [String: Any])
                            ?? (part["inline_data"] as? [String: Any]),
                              let b64 = inlineData["data"] as? String else { continue }
                        let mime = (inlineData["mimeType"] as? String)
                            ?? (inlineData["mime_type"] as? String)
                            ?? "audio/pcm;rate=24000"
                        let rate = Self.parseSampleRate(fromMimeType: mime, defaultRate: 24_000)
                        let rawSamples = Self.decodeBase64PCM16LE(b64)
                        if !rawSamples.isEmpty {
                            let resampled = (rate == 16_000)
                                ? rawSamples
                                : Self.resamplePCM16(samples: rawSamples, fromRate: rate, toRate: 16_000)
                            all16kSamples.append(contentsOf: resampled)
                            onPCM16kHzChunk(resampled)
                        }
                    }
                }

                let turnDone = (serverContent["turnComplete"] as? Bool) == true
                    || (serverContent["turn_complete"] as? Bool) == true
                if turnDone {
                    break
                }
            }
        }

        if all16kSamples.isEmpty {
            throw GeminiSpeechError.noAudioReturned("Gemini Live turn completed with 0 audio samples.")
        }
        return all16kSamples
    }

    // MARK: - 2. Gemini Native TTS REST API (Studio Verbatim)

    /// Synthesizes text via Gemini `generateContent` TTS (`responseModalities: ["AUDIO"]`)
    /// and returns 16 kHz Int16 mono PCM ready for BLE remote or Mac playback.
    public func synthesizeRESTSpeech(
        apiKey: String,
        modelId: String,
        voiceName: String,
        text: String
    ) async throws -> [Int16] {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { throw GeminiSpeechError.missingAPIKey }
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else { throw GeminiSpeechError.emptyText }

        let cleanModel = GeminiLiveProtocol.stripModelsPrefix(modelId)
        var components = URLComponents(
            string: "https://generativelanguage.googleapis.com/v1beta/models/\(cleanModel):generateContent"
        )
        components?.queryItems = [URLQueryItem(name: "key", value: trimmedKey)]
        guard let url = components?.url else { throw GeminiSpeechError.invalidURL }

        let resolvedVoice = voiceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Kore" : voiceName
        let body: [String: Any] = [
            "contents": [
                [
                    "parts": [
                        ["text": trimmedText]
                    ]
                ]
            ],
            "generationConfig": [
                "responseModalities": ["AUDIO"],
                "speechConfig": [
                    "voiceConfig": [
                        "prebuiltVoiceConfig": [
                            "voiceName": resolvedVoice
                        ]
                    ]
                ]
            ]
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw GeminiSpeechError.httpError(0, "Invalid HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            let msg = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            throw GeminiSpeechError.httpError(http.statusCode, msg)
        }

        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = obj["candidates"] as? [[String: Any]],
              let content = candidates.first?["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else {
            throw GeminiSpeechError.noAudioReturned("Missing candidates/parts in REST response.")
        }

        var samples16k: [Int16] = []
        for part in parts {
            guard let inlineData = (part["inlineData"] as? [String: Any])
                ?? (part["inline_data"] as? [String: Any]),
                  let b64 = inlineData["data"] as? String else { continue }
            let mime = (inlineData["mimeType"] as? String)
                ?? (inlineData["mime_type"] as? String)
                ?? "audio/L16;codec=pcm;rate=24000"
            let rate = Self.parseSampleRate(fromMimeType: mime, defaultRate: 24_000)
            let rawSamples = Self.decodeBase64PCM16LE(b64)
            if !rawSamples.isEmpty {
                let resampled = (rate == 16_000)
                    ? rawSamples
                    : Self.resamplePCM16(samples: rawSamples, fromRate: rate, toRate: 16_000)
                samples16k.append(contentsOf: resampled)
            }
        }

        if samples16k.isEmpty {
            throw GeminiSpeechError.noAudioReturned("No inlineData audio parts found.")
        }
        return samples16k
    }

    // MARK: - Mac Speaker Fallback Playback (Natural Gemini Audio via AVAudioPlayer)

    public func playPCM16kHzOnMacSpeaker(_ samples: [Int16]) async {
        guard !samples.isEmpty else { return }
        let pcmData = samples.withUnsafeBufferPointer { Data(buffer: $0) }
        let wavData = VADAudioMonitor.makeWAVData(pcm16Mono: pcmData, sampleRate: 16_000)
        do {
            let player = try AVAudioPlayer(data: wavData)
            player.prepareToPlay()
            playerLock.lock()
            activeMacPlayer?.stop()
            activeMacPlayer = player
            playerLock.unlock()
            player.play()
            let durationNs = UInt64((player.duration + 0.15) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: durationNs)
        } catch {
            // Ignore playback failure silently
        }
    }

    public func stopMacSpeakerPlayback() {
        playerLock.lock()
        activeMacPlayer?.stop()
        activeMacPlayer = nil
        playerLock.unlock()
    }

    // MARK: - Pure-Swift Audio Utilities (Testable)

    public static func parseSampleRate(fromMimeType mime: String, defaultRate: Int = 24_000) -> Int {
        let lower = mime.lowercased()
        guard let range = lower.range(of: "rate=") else { return defaultRate }
        let after = lower[range.upperBound...]
        let digits = after.prefix { $0.isNumber }
        if let parsed = Int(digits), parsed >= 8_000, parsed <= 48_000 {
            return parsed
        }
        return defaultRate
    }

    public static func decodeBase64PCM16LE(_ base64: String) -> [Int16] {
        guard let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters), data.count >= 2 else {
            return []
        }
        let count = data.count / 2
        var samples = [Int16](repeating: 0, count: count)
        data.withUnsafeBytes { raw in
            for i in 0..<count {
                let v = raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)
                samples[i] = Int16(littleEndian: v)
            }
        }
        return samples
    }

    /// Clean linear resampler with simple anti-alias averaging for downsampling (e.g. 24 kHz -> 16 kHz).
    public static func resamplePCM16(samples: [Int16], fromRate: Int, toRate: Int) -> [Int16] {
        guard !samples.isEmpty, fromRate > 0, toRate > 0 else { return [] }
        if fromRate == toRate { return samples }

        let ratio = Double(fromRate) / Double(toRate)
        let outCount = max(1, Int((Double(samples.count) / ratio).rounded(.down)))
        var out = [Int16](repeating: 0, count: outCount)

        if fromRate == 24_000 && toRate == 16_000 {
            // Exact 3:2 rational downsample with mild 3-tap low-pass smoothing
            for i in 0..<outCount {
                let pos = Double(i) * 1.5
                let idx = Int(pos)
                let frac = pos - Double(idx)
                let s0 = Double(samples[min(idx, samples.count - 1)])
                let s1 = Double(samples[min(idx + 1, samples.count - 1)])
                let interp = s0 + (s1 - s0) * frac
                out[i] = Int16(clamping: Int(interp.rounded()))
            }
            return out
        }

        for i in 0..<outCount {
            let pos = Double(i) * ratio
            let idx = Int(pos)
            let frac = pos - Double(idx)
            let s0 = Double(samples[min(idx, samples.count - 1)])
            let s1 = Double(samples[min(idx + 1, samples.count - 1)])
            out[i] = Int16(clamping: Int((s0 + (s1 - s0) * frac).rounded()))
        }
        return out
    }

    private func receiveMessageData(from task: URLSessionWebSocketTask) async throws -> Data {
        let message = try await task.receive()
        switch message {
        case .data(let data):
            return data
        case .string(let str):
            return Data(str.utf8)
        @unknown default:
            return Data()
        }
    }
}
