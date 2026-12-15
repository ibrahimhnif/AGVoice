import XCTest
@testable import AGVoiceCore

final class PromptBuilderTests: XCTestCase {
    func testSmartCleanupIncludesFillerRemovalAndStrictRules() {
        let prompt = PromptBuilder.buildPrompt(mode: .smartCleanup)
        XCTAssertTrue(prompt.contains("verbal fillers"))
        XCTAssertTrue(prompt.contains("Indonesian-English"))
        XCTAssertTrue(prompt.contains("Output ONLY the final transcribed text"))
        XCTAssertTrue(prompt.contains("Do NOT call any tools"))
    }

    func testVerbatimPreservesWordForWordInstruction() {
        let prompt = PromptBuilder.buildPrompt(mode: .verbatim)
        XCTAssertTrue(prompt.contains("verbatim"))
        XCTAssertTrue(prompt.contains("do not rewrite"))
    }

    func testFormalRequestsProfessionalProse() {
        let prompt = PromptBuilder.buildPrompt(mode: .formal)
        XCTAssertTrue(prompt.contains("professional prose"))
        XCTAssertTrue(prompt.contains("email"))
    }

    func testCustomVocabularyIncludedOnlyWhenNonEmpty() {
        let empty = PromptBuilder.buildPrompt(mode: .smartCleanup, customVocabulary: "   \n ")
        XCTAssertFalse(empty.contains("exact spelling"))

        let withVocab = PromptBuilder.buildPrompt(mode: .smartCleanup, customVocabulary: "Antigravity, AGVoice, Kubernetes")
        XCTAssertTrue(withVocab.contains("Antigravity, AGVoice, Kubernetes"))
    }
}
