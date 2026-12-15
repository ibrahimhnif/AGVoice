import Foundation
import XCTest
@testable import AGVoiceCore

final class AgyACPIntegrationTests: XCTestCase {
    func testLiveAudioTranscriptionViaAgyACP() async throws {
        guard ProcessInfo.processInfo.environment["AGVOICE_LIVE_TEST"] == "1" else {
            throw XCTSkip("Set AGVOICE_LIVE_TEST=1 to run live agy acp transcription test.")
        }

        // Generate a tiny real speech sample with macOS say + afconvert
        let tmpDir = FileManager.default.temporaryDirectory
        let aiffURL = tmpDir.appendingPathComponent("agvoice-test-\(UUID().uuidString).aiff")
        let m4aURL = tmpDir.appendingPathComponent("agvoice-test-\(UUID().uuidString).m4a")
        defer {
            try? FileManager.default.removeItem(at: aiffURL)
            try? FileManager.default.removeItem(at: m4aURL)
        }

        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-o", aiffURL.path, "Hello Antigravity, testing voice dictation."]
        try say.run()
        say.waitUntilExit()
        XCTAssertEqual(say.terminationStatus, 0)

        let convert = Process()
        convert.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
        convert.arguments = ["-f", "m4af", "-d", "aac@16000", "-c", "1", aiffURL.path, m4aURL.path]
        try convert.run()
        convert.waitUntilExit()
        XCTAssertEqual(convert.terminationStatus, 0)

        let audioData = try Data(contentsOf: m4aURL)
        XCTAssertGreaterThan(audioData.count, 1000)

        let client = AgyACPClient()
        try await client.warmUp()
        let models = await client.availableModels
        XCTAssertFalse(models.isEmpty)

        let transcript = try await client.transcribe(
            audioData: audioData,
            mimeType: "audio/mp4",
            mode: .smartCleanup,
            modelId: AppSettings.defaultModelId
        )

        await client.shutdown()

        let lowered = transcript.lowercased()
        XCTAssertTrue(lowered.contains("antigravity"), "Unexpected transcript: \(transcript)")
        XCTAssertTrue(lowered.contains("voice") || lowered.contains("dictation"), "Unexpected transcript: \(transcript)")
    }
}
