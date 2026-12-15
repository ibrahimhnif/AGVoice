import XCTest
@testable import AGVoiceCore

final class ACPProtocolTests: XCTestCase {
    func testParseAgentMessageChunkNotification() throws {
        let json = """
        {"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-123","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Halo dunia"}}}}
        """
        let msg = ACPProtocolParser.parseLine(Data(json.utf8))
        XCTAssertEqual(msg, .textChunk(sessionId: "sess-123", text: "Halo dunia"))
    }

    func testParseSuccessResponseAndSessionNewModels() throws {
        let json = """
        {"jsonrpc":"2.0","id":2,"result":{"sessionId":"abc-1","models":{"currentModelId":"gemini-4-neon-high","availableModels":[{"modelId":"gemini-4-hydrogen-low","name":"Gemini 4 Hydrogen (Low)"},{"modelId":"gemini-4-carbon-low","name":"Gemini 4 Carbon (Low)"}]}}}
        """
        let msg = ACPProtocolParser.parseLine(Data(json.utf8))
        guard case .response(let id, let resultData, let err) = msg else {
            return XCTFail("Expected response")
        }
        XCTAssertEqual(id, 2)
        XCTAssertNil(err)
        let session = try XCTUnwrap(resultData.flatMap(ACPProtocolParser.parseSessionNewResult))
        XCTAssertEqual(session.sessionId, "abc-1")
        XCTAssertEqual(session.currentModelId, "gemini-4-neon-high")
        XCTAssertEqual(session.availableModels.count, 2)
        XCTAssertEqual(session.availableModels[0].modelId, "gemini-4-hydrogen-low")
    }

    func testParseRPCErrorResponse() {
        let json = """
        {"jsonrpc":"2.0","id":5,"error":{"code":-32000,"message":"Authentication required"}}
        """
        let msg = ACPProtocolParser.parseLine(Data(json.utf8))
        XCTAssertEqual(
            msg,
            .response(id: 5, resultJSON: nil, error: ACPRPCError(code: -32000, message: "Authentication required"))
        )
    }

    func testAudioLevelNormalizationClampsBounds() {
        XCTAssertEqual(AudioRecorder.normalizeDecibels(-100), 0.0, accuracy: 0.001)
        XCTAssertEqual(AudioRecorder.normalizeDecibels(-55), 0.0, accuracy: 0.001)
        XCTAssertEqual(AudioRecorder.normalizeDecibels(0), 1.0, accuracy: 0.001)
        let mid = AudioRecorder.normalizeDecibels(-29.5)
        XCTAssertEqual(mid, 0.5, accuracy: 0.01)
    }
}
