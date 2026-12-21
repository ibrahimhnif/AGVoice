import CoreGraphics
import XCTest
@testable import AGVoiceCore

final class SkydiveProtocolTests: XCTestCase {
    func testCoachSetupIncludesSlidingWindowCompressionAndOnlySafeTools() throws {
        let json = try SkydiveProtocol.encodeSetupMessage(
            modelId: "gemini-live-1",
            mode: .coach,
            voiceName: "Auto",
            customVocabulary: "AGVoice, Kubernetes"
        )
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let setup = try XCTUnwrap(obj["setup"] as? [String: Any])
        XCTAssertEqual(setup["model"] as? String, "models/gemini-live-1")

        let genCfg = try XCTUnwrap(setup["generationConfig"] as? [String: Any])
        XCTAssertEqual(genCfg["responseModalities"] as? [String], ["AUDIO"])
        XCTAssertNil(genCfg["speechConfig"])

        let picked = SkydiveProtocol.pickDefaultSkydiveModel(from: [
            ACPModelInfo(modelId: "gemini-transcribe-live-1", name: "Transcribe"),
            ACPModelInfo(modelId: "gemini-live-duplex-1", name: "Live Duplex 1"),
            ACPModelInfo(modelId: "gemini-live-1", name: "Live 1")
        ])
        XCTAssertEqual(picked, "gemini-live-1")

        let compression = try XCTUnwrap(setup["contextWindowCompression"] as? [String: Any])
        XCTAssertNotNil(compression["slidingWindow"])

        let tools = try XCTUnwrap(setup["tools"] as? [[String: Any]])
        let decls = try XCTUnwrap(tools.first?["functionDeclarations"] as? [[String: Any]])
        let names = Set(decls.compactMap { $0["name"] as? String })
        XCTAssertEqual(names, ["capture_screen", "highlight_region", "clear_highlights"])
    }

    func testAgentSetupDeclaresComputerUseTools() throws {
        let json = try SkydiveProtocol.encodeSetupMessage(
            modelId: "gemini-2.5-flash-native-audio-preview-12-2025",
            mode: .agent
        )
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let setup = try XCTUnwrap(obj["setup"] as? [String: Any])
        let tools = try XCTUnwrap(setup["tools"] as? [[String: Any]])
        let decls = try XCTUnwrap(tools.first?["functionDeclarations"] as? [[String: Any]])
        let names = Set(decls.compactMap { $0["name"] as? String })
        XCTAssertTrue(names.contains("open_url"))
        XCTAssertTrue(names.contains("focus_app"))
        XCTAssertTrue(names.contains("click_point"))
        XCTAssertTrue(names.contains("drag_point"))
        XCTAssertTrue(names.contains("type_text"))
        XCTAssertTrue(names.contains("press_hotkey"))
        XCTAssertTrue(names.contains("scroll_at"))
        XCTAssertTrue(names.contains("wait_seconds"))
    }

    func testScreenDiffDetectorSkipsStaticFramesAndDetectsRealVisualSteps() {
        let baseGrid = [UInt8](repeating: 100, count: ScreenDiffDetector.sampleCount)
        let fp1 = ScreenFrameFingerprint(grid: baseGrid, appBundleId: "com.google.Chrome")

        // Tiny 2-cell cursor blink -> MUST be skipped (not significant)
        var blinkGrid = baseGrid
        blinkGrid[10] = 200
        blinkGrid[11] = 200
        let fpBlink = ScreenFrameFingerprint(grid: blinkGrid, appBundleId: "com.google.Chrome")
        XCTAssertFalse(ScreenDiffDetector.compare(previous: fp1, current: fpBlink).isSignificant)

        // Switching app with identical pixels -> MUST trigger
        let fpAppSwitch = ScreenFrameFingerprint(grid: baseGrid, appBundleId: "com.apple.Safari")
        XCTAssertTrue(ScreenDiffDetector.compare(previous: fp1, current: fpAppSwitch).isSignificant)

        // Real UI change (20 of 256 cells changed significantly) -> MUST trigger
        var uiGrid = baseGrid
        for i in 0..<20 { uiGrid[i] = 210 }
        let fpUIChange = ScreenFrameFingerprint(grid: uiGrid, appBundleId: "com.google.Chrome")
        XCTAssertTrue(ScreenDiffDetector.compare(previous: fp1, current: fpUIChange).isSignificant)
    }

    func testAutopilotModeDeclaresAllToolsAndCyclesCleanly() throws {
        XCTAssertEqual(SkydiveMode.coach.nextMode, .agent)
        XCTAssertEqual(SkydiveMode.agent.nextMode, .autopilot)
        XCTAssertEqual(SkydiveMode.autopilot.nextMode, .coach)

        let json = try SkydiveProtocol.encodeSetupMessage(modelId: "gemini-4-live", mode: .autopilot)
        XCTAssertTrue(json.contains("FULL AUTOPILOT"))
        XCTAssertTrue(json.contains("wait_seconds"))
        XCTAssertTrue(json.contains("drag_point"))
    }

    func testParseAudioToolCallsInterruptAndUsageMetadata() {
        let audioSample = #"{"serverContent":{"modelTurn":{"parts":[{"inlineData":{"mimeType":"audio/pcm;rate=24000","data":"AQIDBA=="}}]}}}"#
        let audioEvents = SkydiveProtocol.parseServerMessages(Data(audioSample.utf8))
        XCTAssertEqual(audioEvents, [.audioOutput(Data([1, 2, 3, 4]))])

        let interruptSample = #"{"serverContent":{"interrupted":true}}"#
        XCTAssertEqual(SkydiveProtocol.parseServerMessages(Data(interruptSample.utf8)), [.interrupted])

        let toolSample = #"{"toolCall":{"functionCalls":[{"id":"call_1","name":"highlight_region","args":{"x":100,"y":200,"width":80,"height":40,"label":"Submit"}}]}}"#
        let toolEvents = SkydiveProtocol.parseServerMessages(Data(toolSample.utf8))
        XCTAssertEqual(toolEvents.count, 1)
        if case .toolCalls(let calls) = toolEvents.first {
            XCTAssertEqual(calls.count, 1)
            XCTAssertEqual(calls[0].id, "call_1")
            XCTAssertEqual(calls[0].name, "highlight_region")
            XCTAssertEqual(calls[0].decodedArguments()["label"] as? String, "Submit")
        } else {
            XCTFail("Expected .toolCalls event")
        }

        let usageSample = #"{"usageMetadata":{"promptTokenCount":500,"responseTokenCount":120,"totalTokenCount":620}}"#
        XCTAssertEqual(
            SkydiveProtocol.parseServerMessages(Data(usageSample.utf8)),
            [.usageMetadata(SkydiveUsageSnapshot(promptTokens: 500, responseTokens: 120, totalTokens: 620))]
        )
    }

    func testDesktopActionSafetyAndCoordinateMapping() {
        XCTAssertTrue(DesktopActionExecutor.isBlockedHotkey(["cmd", "q"]))
        XCTAssertTrue(DesktopActionExecutor.isBlockedHotkey(["command", "option", "esc"]))
        XCTAssertFalse(DesktopActionExecutor.isBlockedHotkey(["cmd", "l"]))
        XCTAssertFalse(DesktopActionExecutor.isBlockedHotkey(["enter"]))

        let pt = DesktopActionExecutor.normalizedToDisplayPoint(
            x: 500,
            y: 250,
            displayFrame: CGRect(x: 100, y: 0, width: 1000, height: 800)
        )
        XCTAssertEqual(pt.x, 600, accuracy: 0.01)
        XCTAssertEqual(pt.y, 200, accuracy: 0.01)
    }

    func testCostEstimatorTracksFramesAndAudio() {
        var stats = SkydiveCostStats()
        stats.audioInputSeconds = 60
        stats.audioOutputSeconds = 30
        stats.framesSent = 3
        XCTAssertGreaterThan(stats.estimatedIDR, 150)
        XCTAssertTrue(stats.formattedBadge.contains("3 frames"))
    }
}
