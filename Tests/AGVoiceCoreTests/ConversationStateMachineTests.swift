import XCTest
@testable import AGVoiceCore

final class ConversationStateMachineTests: XCTestCase {
    func testHappyPathSpeakEvaluateSendCountdownInject() {
        var sm = ConversationStateMachine(countdownDurationSeconds: 1.5)
        XCTAssertEqual(sm.handle(.startSession), .startVAD)
        XCTAssertEqual(sm.state, .listeningIdle)

        XCTAssertEqual(sm.handle(.speechDetected), .none)
        XCTAssertEqual(sm.state, .speaking(draft: ""))

        XCTAssertEqual(sm.handle(.silenceDetected), .evaluateSegment(existingDraft: ""))
        XCTAssertEqual(sm.state, .evaluating(previousDraft: ""))

        let eval = ConversationEvaluationResult(transcript: "Tolong buatkan desain database.", decision: .send)
        XCTAssertEqual(sm.handle(.evaluationCompleted(eval)), .none)
        XCTAssertEqual(sm.state, .countdown(text: "Tolong buatkan desain database.", remaining: 1.5, waitingForTyping: false))

        // Typing guard delays countdown while user is actively typing
        XCTAssertEqual(sm.handle(.countdownTick(delta: 0.5, userActivelyTyping: true)), .none)
        XCTAssertEqual(sm.state, .countdown(text: "Tolong buatkan desain database.", remaining: 1.5, waitingForTyping: true))

        // Once typing stops, countdown finishes and injects
        XCTAssertEqual(sm.handle(.countdownTick(delta: 0.8, userActivelyTyping: false)), .none)
        XCTAssertEqual(sm.handle(.countdownTick(delta: 0.8, userActivelyTyping: false)), .injectText("Tolong buatkan desain database."))
        XCTAssertEqual(sm.state, .injecting(text: "Tolong buatkan desain database."))

        XCTAssertEqual(sm.handle(.injectionSucceeded), .none)
        XCTAssertEqual(sm.state, .listeningIdle)
    }

    func testSpeakingDuringCountdownCancelsAutoSendAndPreservesDraft() {
        var sm = ConversationStateMachine(countdownDurationSeconds: 1.5)
        sm.handle(.startSession)
        sm.handle(.speechDetected)
        sm.handle(.silenceDetected)
        sm.handle(.evaluationCompleted(.init(transcript: "Pertama kita pakai Redis", decision: .send)))

        // User keeps talking before countdown expires
        XCTAssertEqual(sm.handle(.speechDetected), .none)
        XCTAssertEqual(sm.state, .speaking(draft: "Pertama kita pakai Redis"))

        // Next evaluation receives the preserved draft
        XCTAssertEqual(sm.handle(.silenceDetected), .evaluateSegment(existingDraft: "Pertama kita pakai Redis"))
    }

    func testHoldAndIgnorePreserveDraftProperly() {
        var sm = ConversationStateMachine(countdownDurationSeconds: 1.5)
        sm.handle(.startSession)
        sm.handle(.speechDetected)
        sm.handle(.silenceDetected)
        sm.handle(.evaluationCompleted(.init(transcript: "Jadi arsitekturnya nanti", decision: .hold)))
        XCTAssertEqual(sm.state, .buffering(draft: "Jadi arsitekturnya nanti"))

        // Cough/noise evaluated as ignore must NOT wipe buffered draft
        sm.handle(.speechDetected)
        sm.handle(.silenceDetected)
        sm.handle(.evaluationCompleted(.init(transcript: "hmm", decision: .ignore)))
        XCTAssertEqual(sm.state, .buffering(draft: "Jadi arsitekturnya nanti"))
    }

    func testManualDictationPausesAndResumesConversationSeamlessly() {
        var sm = ConversationStateMachine(countdownDurationSeconds: 1.5)
        sm.handle(.startSession)
        sm.handle(.speechDetected)
        sm.handle(.silenceDetected)
        sm.handle(.evaluationCompleted(.init(transcript: "Draft brainstorming", decision: .hold)))

        // User presses Right Ctrl to dictate in another app
        XCTAssertEqual(sm.handle(.manualDictationStarted), .stopVAD)
        XCTAssertEqual(sm.state, .pausedByManual(previousDraft: "Draft brainstorming"))

        // Manual dictation finishes -> resumes Conversation Mode with draft intact
        XCTAssertEqual(sm.handle(.manualDictationFinished), .startVAD)
        XCTAssertEqual(sm.state, .buffering(draft: "Draft brainstorming"))
    }

    func testTargetLostStopsVADAndAllowsRepin() {
        var sm = ConversationStateMachine(countdownDurationSeconds: 1.0)
        sm.handle(.startSession)
        sm.handle(.speechDetected)
        sm.handle(.silenceDetected)
        sm.handle(.evaluationCompleted(.init(transcript: "Halo", decision: .send)))
        sm.handle(.sendNow)

        XCTAssertEqual(sm.handle(.injectionTargetLost(text: "Halo")), .stopVAD)
        XCTAssertEqual(sm.state, .targetLost(unsentText: "Halo"))

        XCTAssertEqual(sm.handle(.targetRepinned), .startVAD)
        XCTAssertEqual(sm.state, .listeningIdle)
    }
}
