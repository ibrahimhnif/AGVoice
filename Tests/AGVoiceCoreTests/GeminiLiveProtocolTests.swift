import XCTest
@testable import AGVoiceCore

final class GeminiLiveProtocolTests: XCTestCase {
    func testTranscribeLiveSetupUsesTextModalitySmartModeManualVADAndVocab() throws {
        let json = try GeminiLiveProtocol.encodeSetupMessage(
            modelId: "gemini-transcribe-live-1",
            mode: .smartCleanup,
            customVocabulary: "Antigravity Kubernetes SwiftUI",
            useManualVAD: true
        )
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let setup = try XCTUnwrap(obj["setup"] as? [String: Any])
        XCTAssertEqual(setup["model"] as? String, "models/gemini-transcribe-live-1")
        XCTAssertNil(setup["systemInstruction"])

        let genCfg = try XCTUnwrap(setup["generationConfig"] as? [String: Any])
        XCTAssertEqual(genCfg["responseModalities"] as? [String], ["TEXT"])

        let rtCfg = try XCTUnwrap(setup["realtimeInputConfig"] as? [String: Any])
        let aad = try XCTUnwrap(rtCfg["automaticActivityDetection"] as? [String: Any])
        XCTAssertEqual(aad["disabled"] as? Bool, true)

        let trans = try XCTUnwrap(setup["inputAudioTranscription"] as? [String: Any])
        XCTAssertEqual(trans["mode"] as? String, "SMART")
        XCTAssertEqual(trans["customVocabulary"] as? [String], ["Antigravity", "Kubernetes", "SwiftUI"])
    }

    func testConversationalLiveModelSetupUsesAudioModality() throws {
        let json = try GeminiLiveProtocol.encodeSetupMessage(
            modelId: "gemini-2.5-flash-native-audio-preview-09-2025",
            mode: .smartCleanup
        )
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let setup = try XCTUnwrap(obj["setup"] as? [String: Any])
        let genCfg = try XCTUnwrap(setup["generationConfig"] as? [String: Any])
        XCTAssertEqual(genCfg["responseModalities"] as? [String], ["AUDIO"])
        XCTAssertNotNil(setup["systemInstruction"])
    }

    func testParseInterimFinalAndTurnCompleteEvents() {
        XCTAssertEqual(
            GeminiLiveProtocol.parseServerMessage(Data(#"{"setupComplete":{}}"#.utf8)),
            .setupComplete
        )
        XCTAssertEqual(
            GeminiLiveProtocol.parseServerMessage(Data(#"{"serverContent":{"interimInputTranscription":{"text":"halo te"}}}"#.utf8)),
            .interimInputTranscription("halo te")
        )
        XCTAssertEqual(
            GeminiLiveProtocol.parseServerMessage(Data(#"{"serverContent":{"inputTranscription":{"text":"Halo tes live."}}}"#.utf8)),
            .finalInputTranscription("Halo tes live.")
        )
        XCTAssertEqual(
            GeminiLiveProtocol.parseServerMessage(Data(#"{"serverContent":{"generationComplete":true}}"#.utf8)),
            .turnComplete
        )
        XCTAssertEqual(
            GeminiLiveProtocol.parseServerMessage(Data(#"{"serverContent":{"turnComplete":true}}"#.utf8)),
            .turnComplete
        )
        XCTAssertEqual(
            GeminiLiveProtocol.parseServerMessage(Data(#"{"error":{"code":400,"message":"Invalid API key"}}"#.utf8)),
            .error("Invalid API key")
        )
    }

    func testParseDiscoveredModelsRanksTranscribeLiveFirst() {
        let sample = """
        {
          "models": [
            {
              "name": "models/gemini-2.5-flash-native-audio-preview-09-2025",
              "displayName": "Gemini 2.5 Flash Native Audio",
              "supportedGenerationMethods": ["bidiGenerateContent"]
            },
            {
              "name": "models/gemini-transcribe-live-1",
              "displayName": "Gemini Transcribe Live 1",
              "supportedGenerationMethods": ["bidiGenerateContent"]
            },
            {
              "name": "models/gemini-2.5-flash",
              "displayName": "Gemini 2.5 Flash",
              "supportedGenerationMethods": ["generateContent"]
            }
          ]
        }
        """
        let discovered = GeminiLiveProtocol.parseDiscoveredModels(Data(sample.utf8))
        XCTAssertEqual(discovered.liveModels.count, 2)
        XCTAssertEqual(discovered.liveModels.first?.modelId, "gemini-transcribe-live-1")
        XCTAssertTrue(discovered.cleanupModels.contains(where: { $0.modelId == "gemini-2.5-flash" }))
    }
}
