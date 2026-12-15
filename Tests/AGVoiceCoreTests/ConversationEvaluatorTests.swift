import XCTest
@testable import AGVoiceCore

final class ConversationEvaluatorTests: XCTestCase {
    func testParseCleanJSONSendDecision() {
        let raw = #"{"transcript":"Tolong review arsitektur ini.","decision":"send"}"#
        let res = ConversationDecisionParser.parse(raw)
        XCTAssertEqual(res.transcript, "Tolong review arsitektur ini.")
        XCTAssertEqual(res.decision, .send)
    }

    func testParseCodeFencedJSONHoldDecision() {
        let raw = """
        ```json
        {"transcript": "Jadi rencananya nanti kita pakai Redis buat", "decision": "hold"}
        ```
        """
        let res = ConversationDecisionParser.parse(raw)
        XCTAssertEqual(res.transcript, "Jadi rencananya nanti kita pakai Redis buat")
        XCTAssertEqual(res.decision, .hold)
    }

    func testParseIgnoreDecision() {
        let raw = #"{"transcript":"","decision":"ignore"}"#
        let res = ConversationDecisionParser.parse(raw, existingDraft: "Draft lama")
        XCTAssertEqual(res.decision, .ignore)
    }

    func testFallbackPlainTextMergesWithDraft() {
        let res = ConversationDecisionParser.parse("lanjut bagian auth-nya ya", existingDraft: "Pertama setup DB,")
        XCTAssertEqual(res.decision, .send)
        XCTAssertEqual(res.transcript, "Pertama setup DB, lanjut bagian auth-nya ya")
    }

    func testWAVHeaderCreationProducesValidRIFFWave() {
        let pcm = Data(repeating: 0x01, count: 3200)
        let wav = VADAudioMonitor.makeWAVData(pcm16Mono: pcm, sampleRate: 16_000)
        XCTAssertEqual(wav.count, 44 + 3200)
        XCTAssertEqual(String(data: wav.subdata(in: 0..<4), encoding: .ascii), "RIFF")
        XCTAssertEqual(String(data: wav.subdata(in: 8..<12), encoding: .ascii), "WAVE")
        XCTAssertEqual(String(data: wav.subdata(in: 36..<40), encoding: .ascii), "data")
    }

    func testFastPathIgnoresPureFillers() {
        let res = ConversationFastPath.evaluate(newTranscript: "hmm...", existingDraft: "Draft lama", mode: .smartCleanup)
        XCTAssertEqual(res?.decision, .ignore)
        XCTAssertEqual(res?.transcript, "Draft lama")
    }

    func testFastPathHoldsTrailingConnectorsAndPunctuation() {
        let res1 = ConversationFastPath.evaluate(newTranscript: "Jadi rencananya nanti kita pakai Redis terus", existingDraft: "", mode: .smartCleanup)
        XCTAssertEqual(res1?.decision, .hold)
        XCTAssertEqual(res1?.transcript, "Jadi rencananya nanti kita pakai Redis terus")

        let res2 = ConversationFastPath.evaluate(newTranscript: "Coba cek bagian auth,", existingDraft: "", mode: .smartCleanup)
        XCTAssertEqual(res2?.decision, .hold)
    }

    func testFastPathDetectsExplicitSendCommandAndStripsCue() {
        let res = ConversationFastPath.evaluate(newTranscript: "Tolong buatkan unit test kirim sekarang.", existingDraft: "", mode: .smartCleanup)
        XCTAssertEqual(res?.decision, .send)
        XCTAssertEqual(res?.transcript, "Tolong buatkan unit test")
    }

    func testFastPathReturnsNilForAmbiguousCompleteSentence() {
        let res = ConversationFastPath.evaluate(newTranscript: "Tolong review arsitektur ini ya.", existingDraft: "", mode: .smartCleanup)
        XCTAssertNil(res)
    }

    func testParseOneTokenDecisionHandlesKeywords() {
        XCTAssertEqual(ConversationDecisionParser.parseOneTokenDecision("SEND\n"), .send)
        XCTAssertEqual(ConversationDecisionParser.parseOneTokenDecision("hold"), .hold)
        XCTAssertEqual(ConversationDecisionParser.parseOneTokenDecision("IGNORE"), .ignore)
    }

    func testThinkingConfigMatchesOfficialGeminiModelSupport() {
        XCTAssertEqual(ConversationEvaluator.thinkingConfig(for: "gemini-3.5-flash-lite")?["thinkingLevel"] as? String, "MINIMAL")
        XCTAssertEqual(ConversationEvaluator.thinkingConfig(for: "gemini-3.6-flash")?["thinkingLevel"] as? String, "MINIMAL")
        XCTAssertEqual(ConversationEvaluator.thinkingConfig(for: "gemini-3.8-flash")?["thinkingLevel"] as? String, "LOW")
        XCTAssertEqual(ConversationEvaluator.thinkingConfig(for: "gemini-4-hydrogen")?["thinkingLevel"] as? String, "LOW")
        XCTAssertEqual(ConversationEvaluator.thinkingConfig(for: "gemini-2.5-flash")?["thinkingBudget"] as? Int, 0)
    }
}
