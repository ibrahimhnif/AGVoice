import Foundation

public struct TTSVoiceOption: Identifiable, Hashable, Sendable {
    public let id: String       // "" for System Default, else macOS say voice name e.g. "Damayanti"
    public let label: String    // e.g. "Damayanti (Indonesian)"

    public init(id: String, label: String) {
        self.id = id
        self.label = label
    }
}

public enum RemoteSpeechError: LocalizedError {
    case emptyText
    case sayFailed(Int32, String)
    case invalidWAV

    public var errorDescription: String? {
        switch self {
        case .emptyText:
            return "Text to speak is empty."
        case .sayFailed(let code, let detail):
            return "macOS TTS failed (exit \(code)): \(detail)"
        case .invalidWAV:
            return "Generated TTS WAV audio could not be decoded."
        }
    }
}

/// Zero-dependency local TTS synthesizer backed by macOS `/usr/bin/say`.
/// Renders 16 kHz mono 16-bit signed PCM ready to stream directly to AGVoice Remote's GY-PCM5102 DAC.
public enum RemoteSpeechSynthesizer {
    /// Synthesizes text to 16 kHz mono Int16 PCM samples using macOS built-in `say`.
    public static func synthesizePCM16kHz(
        text: String,
        voice: String? = nil,
        rate: Int? = nil
    ) async throws -> [Int16] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw RemoteSpeechError.emptyText }

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let tmpURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("agvoice-tts-\(UUID().uuidString).wav")
                defer { try? FileManager.default.removeItem(at: tmpURL) }

                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/say")
                var args: [String] = [
                    "-o", tmpURL.path,
                    "--file-format=WAVE",
                    "--data-format=LEI16@16000",
                    "--channels=1",
                ]
                if let voice, !voice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    args.append(contentsOf: ["-v", voice])
                }
                if let rate, rate >= 80, rate <= 400 {
                    args.append(contentsOf: ["-r", "\(rate)"])
                }
                args.append(trimmed)
                process.arguments = args

                let stderrPipe = Pipe()
                process.standardError = stderrPipe

                do {
                    try process.run()
                    process.waitUntilExit()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }

                guard process.terminationStatus == 0 else {
                    let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    let errMsg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    continuation.resume(throwing: RemoteSpeechError.sayFailed(process.terminationStatus, errMsg))
                    return
                }

                guard let wavData = try? Data(contentsOf: tmpURL),
                      let samples = parseWAVPCM16(wavData) else {
                    continuation.resume(throwing: RemoteSpeechError.invalidWAV)
                    return
                }
                continuation.resume(returning: samples)
            }
        }
    }

    /// Fallback playback on the Mac's default output speaker when the BLE remote is disconnected.
    public static func speakOnMacSpeaker(
        text: String,
        voice: String? = nil,
        rate: Int? = nil
    ) async throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw RemoteSpeechError.emptyText }

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/say")
                var args: [String] = []
                if let voice, !voice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    args.append(contentsOf: ["-v", voice])
                }
                if let rate, rate >= 80, rate <= 400 {
                    args.append(contentsOf: ["-r", "\(rate)"])
                }
                args.append(trimmed)
                process.arguments = args

                let stderrPipe = Pipe()
                process.standardError = stderrPipe

                do {
                    try process.run()
                    process.waitUntilExit()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }

                if process.terminationStatus == 0 {
                    continuation.resume(returning: ())
                } else {
                    let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    let errMsg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    continuation.resume(throwing: RemoteSpeechError.sayFailed(process.terminationStatus, errMsg))
                }
            }
        }
    }

    /// Parses standard RIFF/WAVE little-endian 16-bit PCM by locating the `data` subchunk
    /// (handles extra `FLLR` / `JUNK` / `LIST` chunks emitted by macOS `say`).
    public static func parseWAVPCM16(_ data: Data) -> [Int16]? {
        guard data.count >= 44 else { return nil }
        guard String(data: data.subdata(in: 0..<4), encoding: .ascii) == "RIFF",
              String(data: data.subdata(in: 8..<12), encoding: .ascii) == "WAVE" else {
            return nil
        }

        var offset = 12
        while offset + 8 <= data.count {
            let chunkId = String(data: data.subdata(in: offset..<(offset + 4)), encoding: .ascii) ?? ""
            let chunkSize = Int(data.withUnsafeBytes {
                UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset + 4, as: UInt32.self))
            })
            let payloadStart = offset + 8
            let payloadEnd = min(data.count, payloadStart + chunkSize)

            if chunkId == "data" {
                let byteCount = (payloadEnd - payloadStart) & ~1
                guard byteCount > 0 else { return [] }
                let sampleCount = byteCount / 2
                var samples = [Int16](repeating: 0, count: sampleCount)
                data.withUnsafeBytes { raw in
                    for i in 0..<sampleCount {
                        let rawVal = raw.loadUnaligned(fromByteOffset: payloadStart + i * 2, as: Int16.self)
                        samples[i] = Int16(littleEndian: rawVal)
                    }
                }
                return samples
            }

            // RIFF chunks are word-aligned (2 bytes)
            let paddedSize = chunkSize + (chunkSize & 1)
            offset = payloadStart + paddedSize
        }
        return nil
    }

    /// Lists recommended + installed macOS `say` voices cleanly.
    public static func curatedVoices() -> [TTSVoiceOption] {
        var options: [TTSVoiceOption] = [
            TTSVoiceOption(id: "", label: "System Default"),
        ]

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        process.arguments = ["-v", "?"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()

        var discovered: [(name: String, locale: String)] = []
        if (try? process.run()) != nil {
            process.waitUntilExit()
            let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            var seen = Set<String>()
            for line in output.split(separator: "\n") {
                let beforeHash = line.split(separator: "#", maxSplits: 1).first ?? line
                let trimmed = beforeHash.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty else { continue }
                let parts = trimmed.split(whereSeparator: { $0.isWhitespace })
                guard parts.count >= 2 else { continue }
                let locale = String(parts.last!)
                let name = parts.dropLast().joined(separator: " ")
                // Skip novelty voices with parentheses in name duplicates
                if name.contains("(") { continue }
                if seen.insert(name).inserted {
                    discovered.append((name: name, locale: locale))
                }
            }
        }

        // Prioritize Indonesian + clean English voices at the top
        let priorityNames = ["Damayanti", "Samantha", "Daniel", "Karen", "Moira", "Rishi", "Tessa", "Alex"]
        var added = Set<String>()
        for p in priorityNames {
            if let match = discovered.first(where: { $0.name == p }) {
                options.append(TTSVoiceOption(id: match.name, label: "\(match.name) (\(match.locale))"))
                added.insert(match.name)
            }
        }
        for item in discovered where !added.contains(item.name) && (item.locale.hasPrefix("id_") || item.locale.hasPrefix("en_")) {
            options.append(TTSVoiceOption(id: item.name, label: "\(item.name) (\(item.locale))"))
            added.insert(item.name)
        }
        return options
    }
}
