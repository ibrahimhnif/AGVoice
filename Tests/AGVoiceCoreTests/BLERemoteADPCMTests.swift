import Foundation
import XCTest
@testable import AGVoiceCore

final class BLERemoteADPCMTests: XCTestCase {
    func testADPCMRoundTripSineWave() {
        let sampleCount = 320
        func makeSine(offset: Int) -> [Int16] {
            (0..<sampleCount).map { i in
                let phase = 2.0 * Double.pi * 440.0 * Double(offset + i) / 16_000.0
                return Int16(sin(phase) * 12_000.0)
            }
        }

        let frame1 = makeSine(offset: 0)
        let frame2 = makeSine(offset: sampleCount)

        var enc = IMAADPCMCodec()
        let pkt1 = BLERemoteManager.makeAudioPacket(seq: 1, flags: 0x01, samples: frame1, encoder: &enc)
        let pkt2 = BLERemoteManager.makeAudioPacket(seq: 2, flags: 0x00, samples: frame2, encoder: &enc)
        XCTAssertEqual(pkt1.count, 166)
        XCTAssertEqual(pkt2.count, 166)

        // Decode packet 2 independently (verifying self-contained header resync on packet loss)
        guard let decoded2 = BLERemoteManager.decodeAudioPacket(pkt2) else {
            XCTFail("Failed to decode ADPCM packet 2")
            return
        }
        XCTAssertEqual(decoded2.count, sampleCount)

        var errSq: Double = 0
        var sigSq: Double = 0
        for i in 0..<sampleCount {
            let diff = Double(decoded2[i]) - Double(frame2[i])
            errSq += diff * diff
            sigSq += Double(frame2[i]) * Double(frame2[i])
        }
        let snrDb = 10.0 * log10(sigSq / max(errSq, 1.0))
        XCTAssertGreaterThan(snrDb, 24.0, "Steady-state IMA-ADPCM round-trip SNR should exceed 24 dB")
    }

    func testParseControlEvent() {
        let raw = Data([0x03, 0x01, 0x2C, 0x01]) // BTN_UP_HOLD, PTT, 300ms (0x012C LE)
        let event = BLERemoteManager.parseControlEvent(raw)
        XCTAssertEqual(event, BLERemoteManager.ControlEvent(type: .buttonUpHold, button: .ptt, durationMs: 300))
    }

    func testRemoteButtonActionCodableAndShortcutDisplay() throws {
        let cmdEnter = RemoteButtonAction.keyboardShortcut(RemoteButtonAction.presetCmdReturn)
        let data = try JSONEncoder().encode(cmdEnter)
        let decoded = try JSONDecoder().decode(RemoteButtonAction.self, from: data)
        XCTAssertEqual(decoded, cmdEnter)
        XCTAssertEqual(decoded.displayString, "Shortcut: ⌘Return")
        XCTAssertEqual(RemoteButtonAction.presetRightArrow.displayString, "→")
    }

    func testParseTelemetryPacket() {
        // version=1, ptt=2 (tapToSpeak), gain=75 (7.5x), vol=85%, hold=35 (350ms),
        // batt=88%, batt_mv=3950 (0x0F6E LE), rms=1200 (0x04B0 LE),
        // flags=0b0001_0101 (micStreaming=1, spk=0, battSensor=1, nr=2 strong), led=2
        let raw = Data([0x01, 0x02, 75, 85, 35, 88, 0x6E, 0x0F, 0xB0, 0x04, 0x15, 0x02])
        guard let telem = BLERemoteManager.parseTelemetry(raw) else {
            XCTFail("Expected valid telemetry")
            return
        }
        XCTAssertEqual(telem.version, 1)
        XCTAssertEqual(telem.pttMode, .tapToSpeak)
        XCTAssertEqual(telem.micGain, 7.5, accuracy: 0.01)
        XCTAssertEqual(telem.speakerVolume, 85)
        XCTAssertEqual(telem.holdThresholdMs, 350)
        XCTAssertEqual(telem.batteryPercent, 88)
        XCTAssertEqual(telem.batteryMillivolts, 3950)
        XCTAssertEqual(telem.micRMS, 1200)
        XCTAssertTrue(telem.isMicStreaming)
        XCTAssertFalse(telem.isSpeakerPlaying)
        XCTAssertTrue(telem.hasBatterySensor)
        XCTAssertEqual(telem.noiseReduction, .strong)
    }

    func testParseWAVWithExtraFillerChunk() {
        // Construct RIFF WAVE with fmt + FLLR + data subchunks (matching macOS `say` output)
        var wav = Data()
        wav.append(contentsOf: "RIFF".utf8)
        wav.append(contentsOf: [0, 0, 0, 0]) // placeholder size
        wav.append(contentsOf: "WAVE".utf8)
        // fmt chunk (16 bytes)
        wav.append(contentsOf: "fmt ".utf8)
        wav.append(contentsOf: [16, 0, 0, 0])
        wav.append(contentsOf: [UInt8](repeating: 0, count: 16))
        // FLLR chunk (6 bytes)
        wav.append(contentsOf: "FLLR".utf8)
        wav.append(contentsOf: [6, 0, 0, 0])
        wav.append(contentsOf: [UInt8](repeating: 0xAA, count: 6))
        // data chunk (3 Int16 samples: 1000, -2000, 32767)
        wav.append(contentsOf: "data".utf8)
        wav.append(contentsOf: [6, 0, 0, 0])
        for s: Int16 in [1000, -2000, 32767] {
            var le = s.littleEndian
            withUnsafeBytes(of: &le) { wav.append(contentsOf: $0) }
        }

        let parsed = RemoteSpeechSynthesizer.parseWAVPCM16(wav)
        XCTAssertEqual(parsed, [1000, -2000, 32767])
    }

    func testHookServerHTTPParserAndSpeakRequestAliases() throws {
        let jsonBody = #"{"summary":"Kerjaan selesai bro","voice":"Damayanti","chime":true}"#
        let rawHTTP = "POST /speak HTTP/1.1\r\nHost: 127.0.0.1:17420\r\nContent-Type: application/json\r\nContent-Length: \(jsonBody.utf8.count)\r\n\r\n\(jsonBody)"
        let parsed = RemoteHookServer.parseHTTPRequest(Data(rawHTTP.utf8))
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.method, "POST")
        XCTAssertEqual(parsed?.path, "/speak")

        let req = try JSONDecoder().decode(RemoteSpeakRequest.self, from: parsed!.body)
        XCTAssertEqual(req.text, "Kerjaan selesai bro")
        XCTAssertEqual(req.voice, "Damayanti")
        XCTAssertEqual(req.chime, true)
    }

    func testExternalRemoteVADAdaptsToHighAmbientNoiseAndStopsCleanly() {
        let vad = VADAudioMonitor()
        vad.silencePauseSeconds = 1.0

        var startedCount = 0
        let completedExp = expectation(description: "VAD segment completes after returning to ambient noise floor")
        var completedSegment: VADRecordedSegment?

        vad.onSpeechStarted = {
            startedCount += 1
        }
        vad.onSegmentComplete = { seg in
            completedSegment = seg
            completedExp.fulfill()
        }

        vad.startExternalInput()
        let framePCM = Data(count: 640) // 20 ms @ 16 kHz Int16 mono
        var t = Date(timeIntervalSince1970: 1000.0)

        // 1. 1.0s of oscillating noisy room ambient (-49 dB to -34.9 dB, reproducing real INMP441 capture!)
        let ambientPattern: [Float] = [-49.0, -45.2, -41.8, -37.5, -34.9, -46.2, -43.0, -37.2, -48.3, -36.1]
        for i in 0..<50 {
            vad.ingestExternalPCM16kHz(framePCM, avgDb: ambientPattern[i % ambientPattern.count], now: t)
            t = t.addingTimeInterval(0.02)
        }
        XCTAssertEqual(startedCount, 0, "Oscillating ambient room noise (-49..-34.9 dB) must not falsely trigger speech")

        // 2. 1.0s of actual speech (-5 to -23 dB)
        for i in 0..<50 {
            vad.ingestExternalPCM16kHz(framePCM, avgDb: (i % 5 == 0) ? -23.0 : -8.0, now: t)
            t = t.addingTimeInterval(0.02)
        }
        XCTAssertEqual(startedCount, 1, "Speech (-8..-23 dB) should trigger speech onset once")

        // 3. 1.3s back to oscillating room ambient (-49..-34.9 dB, including -34.9 dB spikes!)
        for i in 0..<65 {
            vad.ingestExternalPCM16kHz(framePCM, avgDb: ambientPattern[i % ambientPattern.count], now: t)
            t = t.addingTimeInterval(0.02)
        }

        wait(for: [completedExp], timeout: 2.0)
        XCTAssertNotNil(completedSegment)
        XCTAssertGreaterThan(completedSegment?.durationSeconds ?? 0, 0.5)
    }

    func testGeminiResampler24kTo16kAndPauseAction() throws {
        // 24 kHz sine wave (300 samples = 12.5 ms) -> 16 kHz (200 samples = 12.5 ms)
        let inCount = 300
        let input: [Int16] = (0..<inCount).map { i in
            Int16(sin(2.0 * Double.pi * 440.0 * Double(i) / 24_000.0) * 16_000.0)
        }
        let resampled = GeminiSpeechClient.resamplePCM16(samples: input, fromRate: 24_000, toRate: 16_000)
        XCTAssertEqual(resampled.count, 200)
        XCTAssertEqual(GeminiSpeechClient.parseSampleRate(fromMimeType: "audio/pcm;rate=24000"), 24_000)
        XCTAssertEqual(GeminiSpeechClient.parseSampleRate(fromMimeType: "audio/L16;codec=pcm;rate=16000"), 16_000)

        let pauseAction = RemoteButtonAction.toggleLiveChatPause
        let encoded = try JSONEncoder().encode(pauseAction)
        let decoded = try JSONDecoder().decode(RemoteButtonAction.self, from: encoded)
        XCTAssertEqual(decoded, .toggleLiveChatPause)
    }
}
