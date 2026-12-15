package com.agvoice.android.core

import org.junit.Assert.assertEquals
import org.junit.Test

class DisfluencyScrubberTest {
    @Test
    fun removesIndonesianFillersAndStuttersFromRealExample() {
        val input = "Oke, udah, udah aman sih sekarang. Ee, tapi gue pengin ee, kita bisa customize apa, shortcut juga buat Buat nge-pin text box-nya, jadi enggak harus double tap gitu loh. Apakah possible?"
        val cleaned = DisfluencyScrubber.clean(input, TranscriptionMode.SMART_CLEANUP)
        assertEquals(
            "Oke, udah aman sih sekarang. Tapi gue pengin kita bisa customize apa, shortcut juga buat nge-pin text box-nya, jadi enggak harus double tap gitu loh. Apakah possible?",
            cleaned
        )
    }

    @Test
    fun preservesHyphenatedIndonesianReduplication() {
        val input = "Ketika gue pindah-pindah app dan kadang-kadang ngomong pelan-pelan."
        assertEquals(input, DisfluencyScrubber.clean(input, TranscriptionMode.SMART_CLEANUP))
    }

    @Test
    fun verbatimModeLeavesInputUntouched() {
        val input = "Ee, buat Buat tes anu hmm"
        assertEquals(input, DisfluencyScrubber.clean(input, TranscriptionMode.VERBATIM))
    }

    @Test
    fun capitalizesSentenceAfterRemovedLeadingFiller() {
        val input = "Eee, tolong cek yang yang ini ya."
        assertEquals("Tolong cek yang ini ya.", DisfluencyScrubber.clean(input, TranscriptionMode.SMART_CLEANUP))
    }
}
