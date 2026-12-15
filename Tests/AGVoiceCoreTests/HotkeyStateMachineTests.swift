import XCTest
@testable import AGVoiceCore

final class HotkeyStateMachineTests: XCTestCase {
    func testPushToTalkStartsOnDownAndStopsAfterHoldThreshold() {
        var sm = HotkeyStateMachine(holdThresholdSeconds: 0.30)
        let t0 = Date(timeIntervalSince1970: 1000)

        XCTAssertEqual(sm.handle(.shortcutDown(t0)), .startRecording)
        XCTAssertTrue(sm.isRecording)

        // OS key auto-repeat while holding should be ignored
        XCTAssertEqual(sm.handle(.shortcutDown(t0.addingTimeInterval(0.15))), .none)
        XCTAssertTrue(sm.isRecording)

        // Releasing at or after threshold stops and transcribes
        XCTAssertEqual(sm.handle(.shortcutUp(t0.addingTimeInterval(0.45))), .stopAndTranscribe)
        XCTAssertFalse(sm.isRecording)
        XCTAssertEqual(sm.state, .idle)
    }

    func testQuickTapEntersToggleModeAndSecondTapStops() {
        var sm = HotkeyStateMachine(holdThresholdSeconds: 0.30)
        let t0 = Date(timeIntervalSince1970: 2000)

        XCTAssertEqual(sm.handle(.shortcutDown(t0)), .startRecording)
        // Release after 120ms (< 300ms): stays recording in toggle mode
        XCTAssertEqual(sm.handle(.shortcutUp(t0.addingTimeInterval(0.12))), .none)
        XCTAssertTrue(sm.isRecording)

        // Second press after double-tap window stops and transcribes
        XCTAssertEqual(sm.handle(.shortcutDown(t0.addingTimeInterval(3.0))), .stopAndTranscribe)
        XCTAssertEqual(sm.state, .idle)
        XCTAssertFalse(sm.isRecording)

        // Release after stopping is a no-op
        XCTAssertEqual(sm.handle(.shortcutUp(t0.addingTimeInterval(3.1))), .none)
    }

    func testDoubleTapWithinWindowTogglesConversationMode() {
        var sm = HotkeyStateMachine(holdThresholdSeconds: 0.30, doubleTapWindowSeconds: 0.38)
        let t0 = Date(timeIntervalSince1970: 2500)

        // Tap 1 down & quick release
        XCTAssertEqual(sm.handle(.shortcutDown(t0)), .startRecording)
        XCTAssertEqual(sm.handle(.shortcutUp(t0.addingTimeInterval(0.08))), .none)
        XCTAssertTrue(sm.isRecording)

        // Tap 2 within 380ms -> toggles conversation mode instead of stopping dictation
        XCTAssertEqual(sm.handle(.shortcutDown(t0.addingTimeInterval(0.24))), .toggleConversationMode)
        XCTAssertEqual(sm.state, .idle)
        XCTAssertFalse(sm.isRecording)
    }

    func testDoubleTapDisabledStopsDictationInsteadOfTogglingConversation() {
        var sm = HotkeyStateMachine(holdThresholdSeconds: 0.30, doubleTapWindowSeconds: 0.48, doubleTapEnabled: false)
        let t0 = Date(timeIntervalSince1970: 2600)

        XCTAssertEqual(sm.handle(.shortcutDown(t0)), .startRecording)
        XCTAssertEqual(sm.handle(.shortcutUp(t0.addingTimeInterval(0.08))), .none)
        XCTAssertEqual(sm.handle(.shortcutDown(t0.addingTimeInterval(0.20))), .stopAndTranscribe)
        XCTAssertEqual(sm.state, .idle)
    }

    func testEscapeCancelsBothPressingAndToggleModes() {
        var sm = HotkeyStateMachine(holdThresholdSeconds: 0.30)
        let t0 = Date(timeIntervalSince1970: 3000)

        // Cancel while pressing
        XCTAssertEqual(sm.handle(.shortcutDown(t0)), .startRecording)
        XCTAssertEqual(sm.handle(.escapePressed), .cancelRecording)
        XCTAssertEqual(sm.state, .idle)

        // Cancel while in toggle mode
        XCTAssertEqual(sm.handle(.shortcutDown(t0)), .startRecording)
        XCTAssertEqual(sm.handle(.shortcutUp(t0.addingTimeInterval(0.10))), .none)
        XCTAssertEqual(sm.handle(.escapePressed), .cancelRecording)
        XCTAssertEqual(sm.state, .idle)
    }

    func testExactThresholdTreatedAsPushToTalk() {
        var sm = HotkeyStateMachine(holdThresholdSeconds: 0.30)
        let t0 = Date(timeIntervalSince1970: 4000)

        XCTAssertEqual(sm.handle(.shortcutDown(t0)), .startRecording)
        XCTAssertEqual(sm.handle(.shortcutUp(t0.addingTimeInterval(0.30))), .stopAndTranscribe)
        XCTAssertEqual(sm.state, .idle)
    }

    func testShortcutMatchingIgnoresNonStandardFlags() {
        let shortcut = HotkeyShortcut.optionSpace // Option + Space
        XCTAssertTrue(shortcut.matches(keyCode: 49, flags: [.maskAlternate, .maskNonCoalesced]))
        XCTAssertFalse(shortcut.matches(keyCode: 49, flags: [.maskAlternate, .maskCommand]))
        XCTAssertFalse(shortcut.matches(keyCode: 48, flags: [.maskAlternate]))
        XCTAssertEqual(shortcut.displayString, "⌥Space")
    }

    func testSoloModifierRightControlMatchesOnlyRightControl() {
        let rightCtrl = HotkeyShortcut.rightControl
        XCTAssertTrue(rightCtrl.isSoloModifier)
        XCTAssertEqual(rightCtrl.displayString, "Right ⌃")

        // Right Control down (keyCode 62) with .maskControl -> matches
        XCTAssertTrue(rightCtrl.matchesSoloModifierDown(keyCode: 62, flags: [.maskControl, .maskNonCoalesced]))
        // Left Control (keyCode 59) -> must NOT match Right Control
        XCTAssertFalse(rightCtrl.matchesSoloModifierDown(keyCode: 59, flags: [.maskControl]))
        // Right Control + Command -> must NOT match solo down
        XCTAssertFalse(rightCtrl.matchesSoloModifierDown(keyCode: 62, flags: [.maskControl, .maskCommand]))
        // Right Control up (keyCode 62 without .maskControl) -> matches up
        XCTAssertTrue(rightCtrl.matchesSoloModifierUp(keyCode: 62, flags: [.maskNonCoalesced]))
        XCTAssertFalse(rightCtrl.matchesSoloModifierUp(keyCode: 62, flags: [.maskControl]))
    }

    func testLegacyShortcutDecodingDefaultsSoloModifierToFalse() throws {
        let legacyJSON = #"{"keyCode":49,"modifierRawValue":524288}"#
        let decoded = try JSONDecoder().decode(HotkeyShortcut.self, from: Data(legacyJSON.utf8))
        XCTAssertFalse(decoded.isSoloModifier)
        XCTAssertEqual(decoded.keyCode, 49)
        XCTAssertEqual(decoded.displayString, "⌥Space")
    }
}
