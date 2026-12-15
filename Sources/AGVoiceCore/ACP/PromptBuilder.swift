import Foundation

public enum PromptBuilder {
    public static func buildPrompt(
        mode: TranscriptionMode,
        customVocabulary: String = ""
    ) -> String {
        var instructions: [String] = []

        switch mode {
        case .smartCleanup:
            instructions.append(
                """
                Transcribe the attached speech audio accurately. Preserve the speaker's natural language and phrasing (including Indonesian, English, or mixed Indonesian-English code-switching). Remove verbal fillers (such as "eee", "eh", "anu", "umm", "uh"), false starts, and accidental repetitions. Fix punctuation, capitalization, and natural paragraph breaks so the text is immediately ready to send.
                """
            )
        case .verbatim:
            instructions.append(
                """
                Transcribe the attached speech audio verbatim, word-for-word, in the exact language(s) spoken (including Indonesian, English, or mixed speech). Add accurate punctuation and capitalization, but do not rewrite, summarize, or alter the speaker's words.
                """
            )
        case .formal:
            instructions.append(
                """
                Transcribe the attached speech audio and polish it into clear, polite, well-structured professional prose suitable for an email or formal workplace message, matching the speaker's primary language (Indonesian or English). Remove fillers and tighten rambling sentences while preserving the full intended meaning.
                """
            )
        }

        let trimmedVocab = customVocabulary.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedVocab.isEmpty {
            instructions.append(
                "Pay special attention to the exact spelling of these terms, names, or acronyms if mentioned: \(trimmedVocab)."
            )
        }

        instructions.append(
            """
            Strict output rules:
            - Output ONLY the final transcribed text.
            - Do NOT include quotes, markdown code fences, preambles, explanations, or commentary.
            - Do NOT call any tools or read any files.
            - If the audio contains only silence, noise, or no intelligible speech, output an empty string.
            """
        )

        return instructions.joined(separator: "\n\n")
    }
}
