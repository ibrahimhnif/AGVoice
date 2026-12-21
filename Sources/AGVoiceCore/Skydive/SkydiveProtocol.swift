import Foundation

public enum SkydiveMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case coach = "coach"
    case agent = "agent"
    case autopilot = "autopilot"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .coach: return "Screen Coach (Safe & Cheapest)"
        case .agent: return "Interactive Agent (Click & Type)"
        case .autopilot: return "Full Autopilot (Smart Live Vision + Auto Tasks)"
        }
    }

    public var shortBadge: String {
        switch self {
        case .coach: return "Coach"
        case .agent: return "Agent"
        case .autopilot: return "Auto"
        }
    }

    public var summary: String {
        switch self {
        case .coach:
            return "Lihat layar on-demand, jawab dengan suara, & tampilkan highlight penunjuk tanpa klik otomatis."
        case .agent:
            return "Bisa klik, ketik, buka URL, & scroll saat diminta (screenshot otomatis saat bicara & sesudah aksi)."
        case .autopilot:
            return "Full otomatis kayak Skydive: smart change-detected screen stream (skip frame diam biar hemat!) + jalankan multi-step task sampai tuntas (Esc kill-switch)."
        }
    }

    public var allowsDesktopActions: Bool {
        self == .agent || self == .autopilot
    }

    public var nextMode: SkydiveMode {
        switch self {
        case .coach: return .agent
        case .agent: return .autopilot
        case .autopilot: return .coach
        }
    }
}

public struct SkydiveHighlightBox: Equatable, Identifiable, Sendable {
    public let id: String
    /// Normalized 0...1000 coordinates from top-left of screen.
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double
    public let label: String

    public init(
        id: String = UUID().uuidString,
        x: Double,
        y: Double,
        width: Double,
        height: Double,
        label: String
    ) {
        self.id = id
        self.x = max(0, min(1000, x))
        self.y = max(0, min(1000, y))
        self.width = max(12, min(1000 - self.x, width))
        self.height = max(12, min(1000 - self.y, height))
        self.label = label
    }
}

public struct SkydiveToolCall: Equatable, Sendable {
    public let id: String
    public let name: String
    public let argsJSON: String

    public init(id: String, name: String, argsJSON: String) {
        self.id = id
        self.name = name
        self.argsJSON = argsJSON
    }

    public func decodedArguments() -> [String: Any] {
        guard let data = argsJSON.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return obj
    }
}

public struct SkydiveUsageSnapshot: Equatable, Sendable {
    public let promptTokens: Int
    public let responseTokens: Int
    public let totalTokens: Int

    public init(promptTokens: Int, responseTokens: Int, totalTokens: Int) {
        self.promptTokens = promptTokens
        self.responseTokens = responseTokens
        self.totalTokens = totalTokens
    }
}

public enum SkydiveServerEvent: Equatable, Sendable {
    case setupComplete
    case audioOutput(Data)
    case inputTranscript(String)
    case outputTranscript(String)
    case interrupted
    case turnComplete
    case toolCalls([SkydiveToolCall])
    case toolCallCancellation([String])
    case usageMetadata(SkydiveUsageSnapshot)
    case error(String)
    case ignored
}

/// Real-time local cost & token estimator so the user always sees approximate spend in the HUD.
public struct SkydiveCostStats: Equatable, Sendable {
    public var audioInputSeconds: Double = 0
    public var audioOutputSeconds: Double = 0
    public var framesSent: Int = 0
    public var toolCallsExecuted: Int = 0
    public var serverTotalTokens: Int = 0

    public init() {}

    /// Conservative Gemini Live native-audio estimate (~$0.005/min in, ~$0.018/min out, ~$0.0003/JPEG frame).
    public var estimatedUSD: Double {
        let inCost = (audioInputSeconds / 60.0) * 0.005
        let outCost = (audioOutputSeconds / 60.0) * 0.018
        let frameCost = Double(framesSent) * 0.0003
        return inCost + outCost + frameCost
    }

    public var estimatedIDR: Int {
        Int((estimatedUSD * 16_500.0).rounded())
    }

    public var formattedBadge: String {
        let idr = estimatedIDR
        let frameUnit = framesSent == 1 ? "frame" : "frames"
        if idr < 10 {
            return "<Rp 10 · \(framesSent) \(frameUnit)"
        }
        return "~Rp \(idr) · \(framesSent) \(frameUnit)"
    }
}

public enum SkydiveProtocol {
    public static let availableVoices: [String] = ["Auto", "Fola", "Aoede", "Puck", "Kore", "Charon", "Fenrir"]

    /// Picks the best conversational (non-transcribe) bidi Live model from discovered models.
    public static func pickDefaultSkydiveModel(from liveModels: [ACPModelInfo]) -> String {
        let conversational = liveModels.filter { !GeminiLiveProtocol.isTranscribeLiveModel($0.modelId) }
        if let best = conversational.max(by: { skydiveModelPriority($0.modelId) < skydiveModelPriority($1.modelId) }) {
            return best.modelId
        }
        return AppSettings.defaultSkydiveModelId
    }

    private static func skydiveModelPriority(_ id: String) -> Int {
        let lower = id.lowercased()
        var score = 0
        // gemini-live-1 is GA, supports BidiGenerateContent + strong tool calling, and avoids duplex silence billing.
        if lower == "gemini-live-1" || lower.contains("gemini-live-1") { score += 150 }
        else if lower.contains("gemini-4-live") { score += 130 }
        else if lower.contains("3.8-live") { score += 110 }
        else if lower.contains("native-audio") { score += 90 }
        else if lower.contains("live-duplex") { score += 60 }
        if lower.contains("translate") || lower.contains("transcribe") { score -= 100 }
        return score
    }

    public static func encodeSetupMessage(
        modelId: String,
        mode: SkydiveMode,
        voiceName: String = "Auto",
        customVocabulary: String = ""
    ) throws -> String {
        let cleanModel = GeminiLiveProtocol.normalizeModelResourceName(
            modelId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? AppSettings.defaultSkydiveModelId
                : modelId
        )

        let systemText = buildSystemInstruction(mode: mode, customVocabulary: customVocabulary)
        let functionDeclarations = buildFunctionDeclarations(mode: mode)

        var generationConfig: [String: Any] = [
            "responseModalities": ["AUDIO"]
        ]
        let trimmedVoice = voiceName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedVoice.isEmpty && trimmedVoice.lowercased() != "auto" {
            generationConfig["speechConfig"] = [
                "voiceConfig": [
                    "prebuiltVoiceConfig": [
                        "voiceName": trimmedVoice
                    ]
                ]
            ]
        }

        let setup: [String: Any] = [
            "model": cleanModel,
            "generationConfig": generationConfig,
            // Critical cost optimization: sliding-window compression keeps multi-turn token cost flat!
            "contextWindowCompression": [
                "slidingWindow": [:] as [String: Any]
            ],
            "inputAudioTranscription": [:] as [String: Any],
            "outputAudioTranscription": [:] as [String: Any],
            "systemInstruction": [
                "parts": [
                    ["text": systemText]
                ]
            ],
            "tools": [
                [
                    "functionDeclarations": functionDeclarations
                ]
            ]
        ]

        let payload: [String: Any] = ["setup": setup]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [])
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    public static func buildSystemInstruction(mode: SkydiveMode, customVocabulary: String) -> String {
        let base = """
        You are AGVoice Skydive, a fast, sharp, cost-conscious macOS desktop voice collaborator.
        - Reply concisely and naturally in the user's language (Indonesian, English, or mixed Indo-English). Keep spoken replies short (1-3 sentences) unless asked for detail.
        - Screen coordinates use a normalized 0 to 1000 grid where (0,0) is top-left and (1000,1000) is bottom-right of the active display.
        - A fresh screenshot of the user's active screen is automatically sent whenever the user starts speaking and after every desktop action. ALWAYS inspect the MOST RECENT screenshot — never rely on outdated screenshots from earlier turns.
        - If you still need a fresher view mid-turn, call `capture_screen`.
        - Whenever pointing out a UI button or area, call `highlight_region` so the user sees a glowing visual box directly on their screen.
        """

        let modeRule: String
        switch mode {
        case .coach:
            modeRule = """
            - You are currently in SCREEN COACH mode: guide the user with voice and `highlight_region`.
            - If the user asks you to click, type, or edit the browser/apps, politely remind them to tap 'Coach' on the Skydive HUD bar to switch to 'Agent' mode.
            """
        case .agent:
            modeRule = """
            - You are in INTERACTIVE AGENT mode and can directly operate macOS apps and browsers!
            - Browser & App best practices (ALWAYS prefer deterministic tools over blind clicking):
              1. Use `open_url` to open/navigate to any website directly (much faster and 100% reliable).
              2. Use `focus_app` to bring Chrome, Safari, Arc, Notes, Terminal, Slack, etc. to the front before interacting.
              3. To edit a browser URL or search field, use `press_hotkey(['cmd','l'])` then `type_text(..., clear_existing: true, press_enter: true)`, OR click the exact visible input box from the latest screenshot.
              4. Use `wait_seconds` when waiting for a page/app to finish loading.
              5. After every action tool, a fresh screenshot + active UI summary is automatically returned so you can verify the result before your next step.
            - Confirm before irreversible actions (sending money, deleting files, submitting purchases). Keep tool chains tight.
            """
        case .autopilot:
            modeRule = """
            - You are in FULL AUTOPILOT mode (hands-free desktop co-pilot)!
            - You receive live change-detected screen updates automatically whenever the screen visually changes, plus a fresh screenshot + UI summary after every single tool action.
            - Execute the user's ENTIRE multi-step task autonomously end-to-end without stopping to ask permission between routine steps (opening apps/URLs, focusing windows, clicking buttons, typing, scrolling, dragging, waiting for pages to load).
            - Browser & App best practices:
              1. Prefer `open_url` to jump straight to websites, and `focus_app` to switch windows cleanly.
              2. For address bars / search inputs, prefer `press_hotkey(['cmd','l'])` + `type_text(..., clear_existing: true, press_enter: true)`, or click the exact visible input box from the latest screenshot.
              3. If a page or app is still loading, call `wait_seconds` (e.g. 1.5s) to inspect the loaded state before clicking.
              4. Keep chaining actions until the user's goal is visibly completed on screen, then give a concise spoken confirmation.
            - SAFETY: Always pause and ask for verbal confirmation BEFORE irreversible high-impact actions (sending money/payments, deleting files, publishing/sending external emails or messages, submitting checkout orders).
            """
        }

        let vocab = customVocabulary.trimmingCharacters(in: .whitespacesAndNewlines)
        if vocab.isEmpty {
            return "\(base)\n\(modeRule)"
        }
        return "\(base)\n\(modeRule)\n- Domain vocabulary / names to recognize: \(vocab)."
    }

    public static func buildFunctionDeclarations(mode: SkydiveMode) -> [[String: Any]] {
        var decls: [[String: Any]] = [
            [
                "name": "capture_screen",
                "description": "Captures a fresh compressed screenshot and active app UI element summary of the user's current macOS display. Call ONLY when you need updated visual context.",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [
                        "reason": [
                            "type": "STRING",
                            "description": "Brief reason why a fresh screenshot is needed."
                        ]
                    ]
                ]
            ],
            [
                "name": "highlight_region",
                "description": "Draws a glowing visual highlight box and short callout label on the user's screen using normalized 0-1000 coordinates.",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [
                        "x": ["type": "NUMBER", "description": "Left edge (0-1000)."],
                        "y": ["type": "NUMBER", "description": "Top edge (0-1000)."],
                        "width": ["type": "NUMBER", "description": "Box width (12-1000)."],
                        "height": ["type": "NUMBER", "description": "Box height (12-1000)."],
                        "label": ["type": "STRING", "description": "Short label shown above the highlight."]
                    ],
                    "required": ["x", "y", "width", "height", "label"]
                ]
            ],
            [
                "name": "clear_highlights",
                "description": "Removes any active highlight overlays from the user's screen.",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [:] as [String: Any]
                ]
            ]
        ]

        if mode.allowsDesktopActions {
            decls.append(contentsOf: [
                [
                    "name": "open_url",
                    "description": "Opens a URL directly in the user's default macOS browser (e.g. 'https://youtube.com', 'https://github.com'). Always prefer this over clicking the browser address bar when opening a site.",
                    "parameters": [
                        "type": "OBJECT",
                        "properties": [
                            "url": ["type": "STRING", "description": "Full URL starting with https:// or http://."]
                        ],
                        "required": ["url"]
                    ]
                ],
                [
                    "name": "focus_app",
                    "description": "Brings a macOS application to the foreground by name (e.g. 'Google Chrome', 'Safari', 'Arc', 'Finder', 'Notes', 'Slack', 'Terminal').",
                    "parameters": [
                        "type": "OBJECT",
                        "properties": [
                            "app_name": ["type": "STRING", "description": "Name of the macOS application to activate."]
                        ],
                        "required": ["app_name"]
                    ]
                ],
                [
                    "name": "click_point",
                    "description": "Clicks at normalized 0-1000 screen coordinates on the active display.",
                    "parameters": [
                        "type": "OBJECT",
                        "properties": [
                            "x": ["type": "NUMBER", "description": "Horizontal position (0-1000)."],
                            "y": ["type": "NUMBER", "description": "Vertical position (0-1000)."],
                            "double_click": ["type": "BOOLEAN", "description": "Set true for double-click."],
                            "right_click": ["type": "BOOLEAN", "description": "Set true for right-click / context menu."]
                        ],
                        "required": ["x", "y"]
                    ]
                ],
                [
                    "name": "drag_point",
                    "description": "Drags the mouse from normalized (from_x, from_y) to (to_x, to_y) on the active display.",
                    "parameters": [
                        "type": "OBJECT",
                        "properties": [
                            "from_x": ["type": "NUMBER", "description": "Start horizontal position (0-1000)."],
                            "from_y": ["type": "NUMBER", "description": "Start vertical position (0-1000)."],
                            "to_x": ["type": "NUMBER", "description": "End horizontal position (0-1000)."],
                            "to_y": ["type": "NUMBER", "description": "End vertical position (0-1000)."]
                        ],
                        "required": ["from_x", "from_y", "to_x", "to_y"]
                    ]
                ],
                [
                    "name": "type_text",
                    "description": "Inserts text into the currently focused input box on macOS. Optionally clears existing text first with Cmd+A.",
                    "parameters": [
                        "type": "OBJECT",
                        "properties": [
                            "text": ["type": "STRING", "description": "The text to insert."],
                            "clear_existing": ["type": "BOOLEAN", "description": "Set true to select-all (Cmd+A) before pasting to replace existing text."],
                            "press_enter": ["type": "BOOLEAN", "description": "Set true to press Enter after typing."]
                        ],
                        "required": ["text"]
                    ]
                ],
                [
                    "name": "press_hotkey",
                    "description": "Presses a safe macOS keyboard shortcut such as ['cmd','l'], ['cmd','t'], ['cmd','w'], ['cmd','r'], ['enter'], or ['tab'].",
                    "parameters": [
                        "type": "OBJECT",
                        "properties": [
                            "keys": [
                                "type": "ARRAY",
                                "items": ["type": "STRING"],
                                "description": "Ordered modifier and key names (e.g. ['cmd','l'])."
                            ]
                        ],
                        "required": ["keys"]
                    ]
                ],
                [
                    "name": "scroll_at",
                    "description": "Scrolls vertically at normalized 0-1000 screen coordinates. Negative delta_y scrolls down, positive scrolls up.",
                    "parameters": [
                        "type": "OBJECT",
                        "properties": [
                            "x": ["type": "NUMBER", "description": "Horizontal position (0-1000)."],
                            "y": ["type": "NUMBER", "description": "Vertical position (0-1000)."],
                            "delta_y": ["type": "INTEGER", "description": "Scroll amount (e.g. -6 to scroll down, 6 to scroll up)."]
                        ],
                        "required": ["x", "y", "delta_y"]
                    ]
                ],
                [
                    "name": "wait_seconds",
                    "description": "Waits 0.5 to 5 seconds (e.g., for a webpage or app to finish loading), then captures and returns a fresh screenshot.",
                    "parameters": [
                        "type": "OBJECT",
                        "properties": [
                            "seconds": ["type": "NUMBER", "description": "Seconds to wait (clamped 0.5 to 5.0)."]
                        ],
                        "required": ["seconds"]
                    ]
                ]
            ])
        }

        return decls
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

    public static func encodeImageFrame(_ jpegData: Data) throws -> String {
        let payload: [String: Any] = [
            "realtimeInput": [
                "video": [
                    "mimeType": "image/jpeg",
                    "data": jpegData.base64EncodedString()
                ]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [])
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    public static func encodeContextTextTurn(_ text: String, endOfTurn: Bool = false) throws -> String {
        let payload: [String: Any] = [
            "clientContent": [
                "turns": [
                    [
                        "role": "user",
                        "parts": [["text": text]]
                    ]
                ],
                "turnComplete": endOfTurn
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [])
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    public static func encodeToolResponse(id: String, name: String, response: [String: Any]) throws -> String {
        let payload: [String: Any] = [
            "toolResponse": [
                "functionResponses": [
                    [
                        "id": id,
                        "name": name,
                        "response": response
                    ]
                ]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [])
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    public static func parseServerMessages(_ data: Data) -> [SkydiveServerEvent] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }

        var events: [SkydiveServerEvent] = []

        if let errObj = obj["error"] as? [String: Any] {
            let msg = errObj["message"] as? String ?? "Gemini Live API error"
            events.append(.error(msg))
            return events
        }

        if obj["setupComplete"] != nil || obj["setup_complete"] != nil {
            events.append(.setupComplete)
        }

        if let usage = (obj["usageMetadata"] as? [String: Any]) ?? (obj["usage_metadata"] as? [String: Any]) {
            let prompt = (usage["promptTokenCount"] as? Int) ?? (usage["prompt_token_count"] as? Int) ?? 0
            let resp = (usage["responseTokenCount"] as? Int) ?? (usage["response_token_count"] as? Int) ?? 0
            let total = (usage["totalTokenCount"] as? Int) ?? (usage["total_token_count"] as? Int) ?? (prompt + resp)
            if total > 0 {
                events.append(.usageMetadata(SkydiveUsageSnapshot(promptTokens: prompt, responseTokens: resp, totalTokens: total)))
            }
        }

        if let toolCallObj = (obj["toolCall"] as? [String: Any]) ?? (obj["tool_call"] as? [String: Any]),
           let calls = (toolCallObj["functionCalls"] as? [[String: Any]]) ?? (toolCallObj["function_calls"] as? [[String: Any]]) {
            var parsedCalls: [SkydiveToolCall] = []
            for call in calls {
                guard let id = call["id"] as? String,
                      let name = call["name"] as? String else { continue }
                let argsObj = call["args"] ?? [:]
                let argsData = (try? JSONSerialization.data(withJSONObject: argsObj)) ?? Data("{}".utf8)
                let argsStr = String(data: argsData, encoding: .utf8) ?? "{}"
                parsedCalls.append(SkydiveToolCall(id: id, name: name, argsJSON: argsStr))
            }
            if !parsedCalls.isEmpty {
                events.append(.toolCalls(parsedCalls))
            }
        }

        if let cancelObj = (obj["toolCallCancellation"] as? [String: Any]) ?? (obj["tool_call_cancellation"] as? [String: Any]),
           let ids = cancelObj["ids"] as? [String], !ids.isEmpty {
            events.append(.toolCallCancellation(ids))
        }

        if let serverContent = (obj["serverContent"] as? [String: Any]) ?? (obj["server_content"] as? [String: Any]) {
            if (serverContent["interrupted"] as? Bool) == true {
                events.append(.interrupted)
            }

            if let inTrans = (serverContent["inputTranscription"] as? [String: Any])
                ?? (serverContent["input_transcription"] as? [String: Any]),
               let text = inTrans["text"] as? String, !text.isEmpty {
                events.append(.inputTranscript(text))
            }

            if let outTrans = (serverContent["outputTranscription"] as? [String: Any])
                ?? (serverContent["output_transcription"] as? [String: Any]),
               let text = outTrans["text"] as? String, !text.isEmpty {
                events.append(.outputTranscript(text))
            }

            if let modelTurn = (serverContent["modelTurn"] as? [String: Any]) ?? (serverContent["model_turn"] as? [String: Any]),
               let parts = modelTurn["parts"] as? [[String: Any]] {
                for part in parts {
                    if let inline = (part["inlineData"] as? [String: Any]) ?? (part["inline_data"] as? [String: Any]),
                       let mime = (inline["mimeType"] as? String) ?? (inline["mime_type"] as? String),
                       mime.lowercased().hasPrefix("audio/pcm"),
                       let b64 = inline["data"] as? String,
                       let pcm = Data(base64Encoded: b64),
                       !pcm.isEmpty {
                        events.append(.audioOutput(pcm))
                    }
                }
            }

            let isTurnComplete = (serverContent["turnComplete"] as? Bool) == true
                || (serverContent["turn_complete"] as? Bool) == true
            if isTurnComplete {
                events.append(.turnComplete)
            }
        }

        return events.isEmpty ? [.ignored] : events
    }
}
