package com.agvoice.android.core

/**
 * Zero-latency local scrubber for Indonesian & English verbal fillers and accidental stutter repeats
 * that slip past real-time STT models (e.g. "Ee, tapi gue pengin ee, ... buat Buat ...").
 */
object DisfluencyScrubber {
    private val standaloneFillers: Set<String> = setOf(
        "ee", "eee", "eeee", "eeeee",
        "eh", "ehh", "ehhh",
        "em", "emm", "emmm",
        "uh", "uhh", "uhhh",
        "um", "umm", "ummm",
        "hmm", "hmmm", "hm",
        "anu"
    )

    private val preserveDoubles: Set<String> = setOf(
        "had", "that", "very"
    )

    fun clean(text: String, mode: TranscriptionMode): String {
        if (mode == TranscriptionMode.VERBATIM) {
            return text.trim()
        }

        val trimmed = text.trim()
        if (trimmed.isEmpty()) return ""

        val tokens = trimmed.split(Regex("\\s+")).filter { it.isNotEmpty() }
        val filtered = mutableListOf<String>()
        var capitalizeNext = false

        for (rawToken in tokens) {
            val (leadingPunct, core, trailingPunct) = splitPunctuation(rawToken)
            val lowered = core.lowercase()

            // 1. Strip standalone filler tokens (e.g. "Ee,", "ee,", "eh...", "anu,", "umm")
            if (lowered.isNotEmpty() && standaloneFillers.contains(lowered)) {
                val last = filtered.lastOrNull()
                val startsSentence = last == null ||
                    last.endsWith(".") ||
                    last.endsWith("?") ||
                    last.endsWith("!")
                if (startsSentence || rawToken.firstOrNull()?.isUpperCase() == true) {
                    capitalizeNext = true
                }
                if ((trailingPunct.contains('.') || trailingPunct.contains('?') || trailingPunct.contains('!')) &&
                    !trailingPunct.contains("...") &&
                    filtered.isNotEmpty()
                ) {
                    val endChar = trailingPunct.first { it == '.' || it == '?' || it == '!' }
                    val prev = filtered.last()
                    if (!prev.endsWith(".") && !prev.endsWith("?") && !prev.endsWith("!")) {
                        val cleanedLast = prev.trimEnd(',', ';', ':')
                        filtered[filtered.lastIndex] = cleanedLast + endChar
                        capitalizeNext = true
                    }
                }
                continue
            }

            // 2. Collapse accidental immediate word stutter (e.g. "buat Buat", "udah, udah", "yang yang")
            // Never touches hyphenated Indonesian reduplications ("pindah-pindah") because they are one token.
            if (lowered.isNotEmpty() && !preserveDoubles.contains(lowered) && filtered.isNotEmpty()) {
                val prev = filtered.last()
                val (_, prevCore, prevTrailing) = splitPunctuation(prev)
                val prevLower = prevCore.lowercase()
                val prevEndsSentence = prevTrailing.contains('.') ||
                    prevTrailing.contains('?') ||
                    prevTrailing.contains('!')
                if (!prevEndsSentence && prevLower == lowered && leadingPunct.isEmpty()) {
                    if (trailingPunct.isNotEmpty()) {
                        filtered[filtered.lastIndex] = prevCore + trailingPunct
                    } else if (prevTrailing == ",") {
                        filtered[filtered.lastIndex] = prevCore
                    }
                    continue
                }
            }

            var outputToken = rawToken
            if (capitalizeNext && core.isNotEmpty()) {
                val capitalizedCore = core.replaceFirstChar { it.uppercaseChar() }
                outputToken = leadingPunct + capitalizedCore + trailingPunct
                capitalizeNext = false
            }

            filtered.add(outputToken)
        }

        // 3. Final punctuation polish
        var result = filtered.joinToString(" ")
            .replace(" ,", ",")
            .replace(" .", ".")
            .replace(" ?", "?")
            .replace(" !", "!")
            .replace(",,", ",")
            .trim { it.isWhitespace() || it == ',' || it == ';' || it == ':' }

        val firstOrig = trimmed.firstOrNull()
        val firstRes = result.firstOrNull()
        if (firstOrig != null && firstOrig.isUpperCase() && firstRes != null && firstRes.isLowerCase()) {
            result = firstRes.uppercaseChar() + result.substring(1)
        }

        return result
    }

    private data class SplitToken(
        val leading: String,
        val core: String,
        val trailing: String
    )

    private fun splitPunctuation(token: String): SplitToken {
        var start = 0
        while (start < token.length && !token[start].isLetterOrDigit()) {
            start++
        }
        var end = token.length
        while (end > start && !token[end - 1].isLetterOrDigit()) {
            end--
        }
        return SplitToken(
            leading = token.substring(0, start),
            core = token.substring(start, end),
            trailing = token.substring(end)
        )
    }
}
