import Foundation

/// Zero-latency local scrubber for Indonesian & English verbal fillers and accidental stutter repeats
/// that slip past real-time STT models (e.g. "Ee, tapi gue pengin ee, ... buat Buat ...").
public enum DisfluencyScrubber {
    /// Standalone filler tokens safe to remove in Smart Clean-up / Formal modes.
    private static let standaloneFillers: Set<String> = [
        "ee", "eee", "eeee", "eeeee",
        "eh", "ehh", "ehhh",
        "em", "emm", "emmm",
        "uh", "uhh", "uhhh",
        "um", "umm", "ummm",
        "hmm", "hmmm", "hm",
        "anu"
    ]

    /// Words where space-separated repetition can occasionally be intentional; keep conservative list.
    private static let preserveDoubles: Set<String> = [
        "had", "that", "very"
    ]

    public static func clean(_ text: String, mode: TranscriptionMode) -> String {
        guard mode != .verbatim else {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        let tokens = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var filtered: [String] = []
        var capitalizeNext = false

        for rawToken in tokens {
            let (leadingPunct, core, trailingPunct) = splitPunctuation(rawToken)
            let lowered = core.lowercased()

            // 1. Strip standalone filler tokens (e.g. "Ee,", "ee,", "eh...", "anu,", "umm")
            if !lowered.isEmpty && standaloneFillers.contains(lowered) {
                let startsSentence = filtered.isEmpty
                    || (filtered.last?.hasSuffix(".") == true)
                    || (filtered.last?.hasSuffix("?") == true)
                    || (filtered.last?.hasSuffix("!") == true)
                if startsSentence || rawToken.first?.isUppercase == true {
                    capitalizeNext = true
                }
                // Preserve terminal sentence punctuation if filler was at sentence end (rare)
                if (trailingPunct.contains(".") || trailingPunct.contains("?") || trailingPunct.contains("!"))
                    && !trailingPunct.contains("...")
                    && !filtered.isEmpty {
                    let endChar = trailingPunct.first(where: { $0 == "." || $0 == "?" || $0 == "!" })!
                    if let last = filtered.last, !last.hasSuffix("."), !last.hasSuffix("?"), !last.hasSuffix("!") {
                        let cleanedLast = last.trimmingCharacters(in: CharacterSet(charactersIn: ",;:"))
                        filtered[filtered.count - 1] = cleanedLast + String(endChar)
                        capitalizeNext = true
                    }
                }
                continue
            }

            // 2. Collapse accidental immediate word stutter (e.g. "buat Buat", "udah, udah", "yang yang")
            // Never touches hyphenated Indonesian reduplications ("pindah-pindah") because they are one token.
            if !lowered.isEmpty && !preserveDoubles.contains(lowered), let prev = filtered.last {
                let (_, prevCore, prevTrailing) = splitPunctuation(prev)
                let prevLower = prevCore.lowercased()
                let prevEndsSentence = prevTrailing.contains(".") || prevTrailing.contains("?") || prevTrailing.contains("!")
                if !prevEndsSentence && prevLower == lowered && leadingPunct.isEmpty {
                    // Keep the second token's trailing punctuation if present, preserving original capitalization of first
                    if !trailingPunct.isEmpty {
                        filtered[filtered.count - 1] = prevCore + trailingPunct
                    } else if prevTrailing == "," {
                        // Drop stutter comma from "udah, udah" -> "udah"
                        filtered[filtered.count - 1] = prevCore
                    }
                    continue
                }
            }

            var outputToken = rawToken
            if capitalizeNext && leadingPunct.isEmpty && !core.isEmpty {
                outputToken = core.prefix(1).uppercased() + core.dropFirst() + trailingPunct
                capitalizeNext = false
            } else if capitalizeNext && !core.isEmpty {
                outputToken = leadingPunct + core.prefix(1).uppercased() + core.dropFirst() + trailingPunct
                capitalizeNext = false
            }

            filtered.append(outputToken)
        }

        // 3. Final punctuation polish
        var result = filtered.joined(separator: " ")
        result = result.replacingOccurrences(of: " ,", with: ",")
        result = result.replacingOccurrences(of: " .", with: ".")
        result = result.replacingOccurrences(of: " ?", with: "?")
        result = result.replacingOccurrences(of: " !", with: "!")
        result = result.replacingOccurrences(of: ",,", with: ",")
        result = result.trimmingCharacters(in: CharacterSet(charactersIn: ",;:").union(.whitespacesAndNewlines))

        // Ensure first character is capitalized if original started with uppercase
        if let firstOrig = trimmed.first, firstOrig.isUppercase, let firstRes = result.first, firstRes.isLowercase {
            result = firstRes.uppercased() + result.dropFirst()
        }

        return result
    }

    private static func splitPunctuation(_ token: String) -> (leading: String, core: String, trailing: String) {
        let scalars = Array(token.unicodeScalars)
        var start = 0
        while start < scalars.count && !CharacterSet.alphanumerics.contains(scalars[start]) {
            start += 1
        }
        var end = scalars.count
        while end > start && !CharacterSet.alphanumerics.contains(scalars[end - 1]) {
            end -= 1
        }
        let leading = String(String.UnicodeScalarView(scalars[0..<start]))
        let core = String(String.UnicodeScalarView(scalars[start..<end]))
        let trailing = String(String.UnicodeScalarView(scalars[end..<scalars.count]))
        return (leading, core, trailing)
    }
}
