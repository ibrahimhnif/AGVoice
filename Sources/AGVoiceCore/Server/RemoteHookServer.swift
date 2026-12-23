import Foundation
import Network

public struct RemoteSpeakRequest: Codable, Sendable, Equatable {
    public let text: String
    public let engine: String?
    public let voice: String?
    public let rate: Int?
    public let chime: Bool?
    public let interrupt: Bool?
    public let fallbackMac: Bool?
    public let wait: Bool?

    enum CodingKeys: String, CodingKey {
        case text
        case message
        case summary
        case engine
        case voice
        case rate
        case chime
        case interrupt
        case fallbackMac = "fallback_mac"
        case wait
    }

    public init(
        text: String,
        engine: String? = nil,
        voice: String? = nil,
        rate: Int? = nil,
        chime: Bool? = nil,
        interrupt: Bool? = nil,
        fallbackMac: Bool? = nil,
        wait: Bool? = nil
    ) {
        self.text = text
        self.engine = engine
        self.voice = voice
        self.rate = rate
        self.chime = chime
        self.interrupt = interrupt
        self.fallbackMac = fallbackMac
        self.wait = wait
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let t = try c.decodeIfPresent(String.self, forKey: .text)
            ?? c.decodeIfPresent(String.self, forKey: .message)
            ?? c.decodeIfPresent(String.self, forKey: .summary)
            ?? ""
        self.text = t
        self.engine = try c.decodeIfPresent(String.self, forKey: .engine)
        self.voice = try c.decodeIfPresent(String.self, forKey: .voice)
        self.rate = try c.decodeIfPresent(Int.self, forKey: .rate)
        self.chime = try c.decodeIfPresent(Bool.self, forKey: .chime)
        self.interrupt = try c.decodeIfPresent(Bool.self, forKey: .interrupt)
        self.fallbackMac = try c.decodeIfPresent(Bool.self, forKey: .fallbackMac)
        self.wait = try c.decodeIfPresent(Bool.self, forKey: .wait)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(text, forKey: .text)
        try c.encodeIfPresent(engine, forKey: .engine)
        try c.encodeIfPresent(voice, forKey: .voice)
        try c.encodeIfPresent(rate, forKey: .rate)
        try c.encodeIfPresent(chime, forKey: .chime)
        try c.encodeIfPresent(interrupt, forKey: .interrupt)
        try c.encodeIfPresent(fallbackMac, forKey: .fallbackMac)
        try c.encodeIfPresent(wait, forKey: .wait)
    }
}

public struct RemoteConfigPatchRequest: Codable, Sendable, Equatable {
    public let micGain: Double?
    public let speakerVolume: Int?
    public let pttMode: String?
    public let holdThresholdMs: Int?

    enum CodingKeys: String, CodingKey {
        case micGain = "mic_gain"
        case speakerVolume = "speaker_volume"
        case pttMode = "ptt_mode"
        case holdThresholdMs = "hold_threshold_ms"
    }
}

public struct RemoteHookStatusSnapshot: Codable, Sendable {
    public let ok: Bool
    public let remoteConnected: Bool
    public let device: String?
    public let battery: Int?
    public let micGain: Double
    public let speakerVolume: Int
    public let pttMode: String
    public let port: Int

    enum CodingKeys: String, CodingKey {
        case ok
        case remoteConnected = "remote_connected"
        case device
        case battery
        case micGain = "mic_gain"
        case speakerVolume = "speaker_volume"
        case pttMode = "ptt_mode"
        case port
    }

    public init(
        ok: Bool = true,
        remoteConnected: Bool,
        device: String?,
        battery: Int?,
        micGain: Double,
        speakerVolume: Int,
        pttMode: String,
        port: Int
    ) {
        self.ok = ok
        self.remoteConnected = remoteConnected
        self.device = device
        self.battery = battery
        self.micGain = micGain
        self.speakerVolume = speakerVolume
        self.pttMode = pttMode
        self.port = port
    }
}

public struct RemoteHookDebugSnapshot: Codable, Sendable {
    public let ok: Bool
    public let remoteConnected: Bool
    public let bleMicStreaming: Bool
    public let bleAudioFrames: UInt64
    public let bleLastFrameMsAgo: Int
    public let bleLastAvgDb: Float
    public let lastButtonEvent: String
    public let conversationState: String
    public let conversationMicSource: String
    public let conversationUsingRemoteMic: Bool
    public let isRemoteRecording: Bool
    public let micGain: Double
    public let noiseReduction: String
    public let speakerVolume: Int
    public let pttMode: String
    public let telemMicRMS: Int
    public let vad: VADDebugSnapshot

    enum CodingKeys: String, CodingKey {
        case ok
        case remoteConnected = "remote_connected"
        case bleMicStreaming = "ble_mic_streaming"
        case bleAudioFrames = "ble_audio_frames"
        case bleLastFrameMsAgo = "ble_last_frame_ms_ago"
        case bleLastAvgDb = "ble_last_avg_db"
        case lastButtonEvent = "last_button_event"
        case conversationState = "conversation_state"
        case conversationMicSource = "conversation_mic_source"
        case conversationUsingRemoteMic = "conversation_using_remote_mic"
        case isRemoteRecording = "is_remote_recording"
        case micGain = "mic_gain"
        case noiseReduction = "noise_reduction"
        case speakerVolume = "speaker_volume"
        case pttMode = "ptt_mode"
        case telemMicRMS = "telem_mic_rms"
        case vad
    }

    public init(
        ok: Bool = true,
        remoteConnected: Bool,
        bleMicStreaming: Bool,
        bleAudioFrames: UInt64,
        bleLastFrameMsAgo: Int,
        bleLastAvgDb: Float,
        lastButtonEvent: String,
        conversationState: String,
        conversationMicSource: String,
        conversationUsingRemoteMic: Bool,
        isRemoteRecording: Bool,
        micGain: Double,
        noiseReduction: String,
        speakerVolume: Int,
        pttMode: String,
        telemMicRMS: Int,
        vad: VADDebugSnapshot
    ) {
        self.ok = ok
        self.remoteConnected = remoteConnected
        self.bleMicStreaming = bleMicStreaming
        self.bleAudioFrames = bleAudioFrames
        self.bleLastFrameMsAgo = bleLastFrameMsAgo
        self.bleLastAvgDb = bleLastAvgDb
        self.lastButtonEvent = lastButtonEvent
        self.conversationState = conversationState
        self.conversationMicSource = conversationMicSource
        self.conversationUsingRemoteMic = conversationUsingRemoteMic
        self.isRemoteRecording = isRemoteRecording
        self.micGain = micGain
        self.noiseReduction = noiseReduction
        self.speakerVolume = speakerVolume
        self.pttMode = pttMode
        self.telemMicRMS = telemMicRMS
        self.vad = vad
    }
}

public struct RemoteSpeakOutcome: Codable, Sendable {
    public let ok: Bool
    public let target: String // "remote", "mac_fallback", "skipped"
    public let chars: Int
    public let error: String?

    public init(ok: Bool, target: String, chars: Int, error: String? = nil) {
        self.ok = ok
        self.target = target
        self.chars = chars
        self.error = error
    }
}

/// Zero-dependency loopback-only (`127.0.0.1`) HTTP server allowing AI agents (Antigravity, Claude Code, Codex, scripts)
/// to speak summaries, play chimes, or configure AGVoice Remote via simple HTTP POST calls.
public final class RemoteHookServer: ObservableObject {
    @Published public private(set) var isRunning: Bool = false
    @Published public private(set) var activePort: Int = 17420
    @Published public private(set) var lastError: String? = nil

    public var statusProvider: (() async -> RemoteHookStatusSnapshot)?
    public var debugProvider: (() async -> RemoteHookDebugSnapshot)?
    public var onSpeak: ((RemoteSpeakRequest) async -> RemoteSpeakOutcome)?
    public var onChime: ((String) async -> Bool)?
    public var onStopSpeaker: (() async -> Void)?
    public var onConfigPatch: ((RemoteConfigPatchRequest) async -> RemoteHookStatusSnapshot)?

    private let queue = DispatchQueue(label: "com.agvoice.hook.server", qos: .userInitiated)
    private var listener: NWListener?

    public init() {}

    public func start(port: Int) {
        stop()
        let clampedPort = max(1024, min(65535, port))
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clampedPort)) else {
            DispatchQueue.main.async {
                self.lastError = "Invalid port \(port)"
                self.isRunning = false
            }
            return
        }

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host.ipv4(.loopback),
            port: nwPort
        )

        do {
            let listener = try NWListener(using: params)
            self.listener = listener
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                DispatchQueue.main.async {
                    switch state {
                    case .ready:
                        self.isRunning = true
                        self.activePort = clampedPort
                        self.lastError = nil
                    case .failed(let err):
                        self.isRunning = false
                        self.lastError = err.localizedDescription
                    case .cancelled:
                        self.isRunning = false
                    default:
                        break
                    }
                }
            }
            listener.newConnectionHandler = { [weak self] conn in
                self?.handleConnection(conn)
            }
            listener.start(queue: queue)
        } catch {
            DispatchQueue.main.async {
                self.isRunning = false
                self.lastError = error.localizedDescription
            }
        }
    }

    public func stop() {
        listener?.cancel()
        listener = nil
        DispatchQueue.main.async {
            self.isRunning = false
        }
    }

    private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        receiveHTTPRequest(on: conn, buffer: Data())
    }

    private func receiveHTTPRequest(on conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] content, _, isComplete, error in
            guard let self else {
                conn.cancel()
                return
            }
            var accumulated = buffer
            if let content, !content.isEmpty {
                accumulated.append(content)
            }

            if let parsed = Self.parseHTTPRequest(accumulated) {
                Task {
                    let response = await self.route(parsed)
                    self.sendResponse(response, on: conn)
                }
                return
            }

            if isComplete || error != nil || accumulated.count > 512 * 1024 {
                self.sendResponse(Self.jsonResponse(status: 400, body: ["ok": false, "error": "Malformed HTTP request"]), on: conn)
                return
            }

            self.receiveHTTPRequest(on: conn, buffer: accumulated)
        }
    }

    public struct ParsedHTTPRequest: Sendable {
        public let method: String
        public let path: String
        public let headers: [String: String]
        public let body: Data
    }

    public static func parseHTTPRequest(_ data: Data) -> ParsedHTTPRequest? {
        let separator = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n
        guard let headerEndRange = data.range(of: separator) else { return nil }
        let headerData = data.subdata(in: 0..<headerEndRange.lowerBound)
        guard let headerText = String(data: headerData, encoding: .utf8) else { return nil }

        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0]).uppercased()
        let rawPath = String(parts[1])
        let path = rawPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawPath

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = val
        }

        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        let bodyStart = headerEndRange.upperBound
        let availableBody = data.count - bodyStart
        if availableBody < contentLength {
            return nil // wait for remaining bytes
        }
        let body = data.subdata(in: bodyStart..<(bodyStart + contentLength))
        return ParsedHTTPRequest(method: method, path: path, headers: headers, body: body)
    }

    private func route(_ req: ParsedHTTPRequest) async -> Data {
        switch (req.method, req.path) {
        case ("GET", "/health"), ("GET", "/status"), ("GET", "/"):
            if let provider = statusProvider {
                let snap = await provider()
                return Self.encodableJSONResponse(status: 200, value: snap)
            }
            return Self.jsonResponse(status: 200, body: ["ok": true])

        case ("GET", "/debug"):
            if let provider = debugProvider {
                let snap = await provider()
                return Self.encodableJSONResponse(status: 200, value: snap)
            }
            return Self.jsonResponse(status: 503, body: ["ok": false, "error": "Debug provider unavailable"])

        case ("POST", "/speak"):
            let speakReq: RemoteSpeakRequest
            let contentType = (req.headers["content-type"] ?? "").lowercased()
            if contentType.contains("application/json") || req.body.first == UInt8(ascii: "{") {
                guard let decoded = try? JSONDecoder().decode(RemoteSpeakRequest.self, from: req.body) else {
                    return Self.jsonResponse(status: 400, body: ["ok": false, "error": "Invalid JSON body; expected {\"text\": \"...\"}"])
                }
                speakReq = decoded
            } else {
                let plain = String(data: req.body, encoding: .utf8) ?? ""
                speakReq = RemoteSpeakRequest(text: plain)
            }

            let trimmed = speakReq.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                return Self.jsonResponse(status: 400, body: ["ok": false, "error": "Field 'text' is empty"])
            }
            guard let handler = onSpeak else {
                return Self.jsonResponse(status: 503, body: ["ok": false, "error": "Speak handler unavailable"])
            }
            let outcome = await handler(speakReq)
            return Self.encodableJSONResponse(status: outcome.ok ? 200 : 500, value: outcome)

        case ("POST", "/chime"):
            var chimeName = "sent"
            if let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
               let c = obj["chime"] as? String {
                chimeName = c
            } else if let plain = String(data: req.body, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !plain.isEmpty {
                chimeName = plain
            }
            let played = await (onChime?(chimeName) ?? false)
            return Self.jsonResponse(status: 200, body: ["ok": played, "chime": chimeName])

        case ("POST", "/stop"):
            await onStopSpeaker?()
            return Self.jsonResponse(status: 200, body: ["ok": true, "stopped": true])

        case ("POST", "/config"):
            guard let patch = try? JSONDecoder().decode(RemoteConfigPatchRequest.self, from: req.body) else {
                return Self.jsonResponse(status: 400, body: ["ok": false, "error": "Invalid config JSON"])
            }
            if let handler = onConfigPatch {
                let updated = await handler(patch)
                return Self.encodableJSONResponse(status: 200, value: updated)
            }
            return Self.jsonResponse(status: 503, body: ["ok": false, "error": "Config handler unavailable"])

        default:
            return Self.jsonResponse(status: 404, body: [
                "ok": false,
                "error": "Not found. Available: GET /status, POST /speak, POST /chime, POST /stop, POST /config"
            ])
        }
    }

    private func sendResponse(_ data: Data, on conn: NWConnection) {
        conn.send(content: data, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }

    private static func statusLine(_ code: Int) -> String {
        switch code {
        case 200: return "200 OK"
        case 400: return "400 Bad Request"
        case 404: return "404 Not Found"
        case 500: return "500 Internal Server Error"
        case 503: return "503 Service Unavailable"
        default: return "\(code) OK"
        }
    }

    private static func encodableJSONResponse<T: Encodable>(status: Int, value: T) -> Data {
        let payload = (try? JSONEncoder().encode(value)) ?? Data("{\"ok\":false}".utf8)
        let header = "HTTP/1.1 \(statusLine(status))\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n\r\n"
        var out = Data(header.utf8)
        out.append(payload)
        return out
    }

    private static func jsonResponse(status: Int, body: [String: Any]) -> Data {
        let payload = (try? JSONSerialization.data(withJSONObject: body)) ?? Data("{\"ok\":false}".utf8)
        let header = "HTTP/1.1 \(statusLine(status))\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n\r\n"
        var out = Data(header.utf8)
        out.append(payload)
        return out
    }
}
