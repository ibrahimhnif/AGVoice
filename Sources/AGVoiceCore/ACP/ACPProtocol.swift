import Foundation

public struct ACPModelInfo: Identifiable, Equatable, Codable, Sendable {
    public let modelId: String
    public let name: String

    public var id: String { modelId }

    public init(modelId: String, name: String) {
        self.modelId = modelId
        self.name = name
    }
}

public struct ACPRPCError: Equatable, Sendable {
    public let code: Int
    public let message: String

    public init(code: Int, message: String) {
        self.code = code
        self.message = message
    }
}

public enum ACPIncomingMessage: Equatable, Sendable {
    case response(id: Int, resultJSON: Data?, error: ACPRPCError?)
    case textChunk(sessionId: String, text: String)
    case otherNotification(method: String)
}

public struct ACPSessionInfo: Equatable, Sendable {
    public let sessionId: String
    public let currentModelId: String?
    public let availableModels: [ACPModelInfo]

    public init(sessionId: String, currentModelId: String?, availableModels: [ACPModelInfo]) {
        self.sessionId = sessionId
        self.currentModelId = currentModelId
        self.availableModels = availableModels
    }
}

public enum ACPProtocolParser {
    public static func parseLine(_ data: Data) -> ACPIncomingMessage? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        if let id = obj["id"] as? Int {
            var rpcError: ACPRPCError?
            if let errDict = obj["error"] as? [String: Any] {
                let code = errDict["code"] as? Int ?? -1
                let msg = errDict["message"] as? String ?? "Unknown ACP error"
                rpcError = ACPRPCError(code: code, message: msg)
            }

            var resultData: Data?
            if let resultObj = obj["result"] {
                resultData = try? JSONSerialization.data(withJSONObject: resultObj)
            }

            return .response(id: id, resultJSON: resultData, error: rpcError)
        }

        if let method = obj["method"] as? String {
            if method == "session/update",
               let params = obj["params"] as? [String: Any],
               let sessionId = params["sessionId"] as? String,
               let update = params["update"] as? [String: Any],
               let updateType = update["sessionUpdate"] as? String,
               updateType == "agent_message_chunk",
               let content = update["content"] as? [String: Any],
               (content["type"] as? String) == "text",
               let text = content["text"] as? String {
                return .textChunk(sessionId: sessionId, text: text)
            }
            return .otherNotification(method: method)
        }

        return nil
    }

    public static func parseSessionNewResult(_ data: Data) -> ACPSessionInfo? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sessionId = obj["sessionId"] as? String else {
            return nil
        }

        var currentModel: String?
        var models: [ACPModelInfo] = []

        if let modelsDict = obj["models"] as? [String: Any] {
            currentModel = modelsDict["currentModelId"] as? String
            if let avail = modelsDict["availableModels"] as? [[String: Any]] {
                for item in avail {
                    if let modelId = item["modelId"] as? String {
                        let name = item["name"] as? String ?? modelId
                        models.append(ACPModelInfo(modelId: modelId, name: name))
                    }
                }
            }
        }

        return ACPSessionInfo(
            sessionId: sessionId,
            currentModelId: currentModel,
            availableModels: models
        )
    }

    public static func encodeRequest(id: Int, method: String, params: [String: Any]) throws -> Data {
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params
        ]
        var data = try JSONSerialization.data(withJSONObject: payload, options: [])
        data.append(0x0A) // newline delimiter
        return data
    }
}
