package com.agvoice.android.core

enum class TranscriptionMode(
    val rawValue: String,
    val displayName: String,
    val shortBadge: String,
    val summary: String
) {
    SMART_CLEANUP(
        rawValue = "smart_cleanup",
        displayName = "Smart Clean-up",
        shortBadge = "Clean-up",
        summary = "Hapus filler (eee/anu), rapikan tanda baca, tetap natural campur Indo-Inggris"
    ),
    VERBATIM(
        rawValue = "verbatim",
        displayName = "Verbatim",
        shortBadge = "Verbatim",
        summary = "Transkrip apa adanya sesuai ucapan"
    ),
    FORMAL(
        rawValue = "formal",
        displayName = "Formal / Email",
        shortBadge = "Formal",
        summary = "Rapikan menjadi bahasa profesional untuk email atau pesan formal"
    );

    fun next(): TranscriptionMode {
        val values = entries
        return values[(ordinal + 1) % values.size]
    }

    companion object {
        fun fromRawValue(raw: String?): TranscriptionMode =
            entries.firstOrNull { it.rawValue == raw } ?: SMART_CLEANUP
    }
}
