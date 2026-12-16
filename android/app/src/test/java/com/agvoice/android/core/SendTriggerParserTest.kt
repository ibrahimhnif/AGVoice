package com.agvoice.android.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class SendTriggerParserTest {
    @Test
    fun stripsIndonesianKirimSekarangAndTriggersAutoSend() {
        val res = SendTriggerParser.parse(
            transcript = "Tolong ingetin beli rantai sepeda besok pagi, kirim sekarang.",
            autoSendEnabled = false,
            voiceTriggerEnabled = true
        )
        assertEquals("Tolong ingetin beli rantai sepeda besok pagi", res.text)
        assertTrue(res.shouldAutoSend)
        assertTrue(res.triggeredByVoice)
    }

    @Test
    fun stripsEnglishSendNowWithPunctuation() {
        val res = SendTriggerParser.parse(
            transcript = "Summarize my unread emails send now!",
            autoSendEnabled = false,
            voiceTriggerEnabled = true
        )
        assertEquals("Summarize my unread emails", res.text)
        assertTrue(res.shouldAutoSend)
        assertTrue(res.triggeredByVoice)
    }

    @Test
    fun standaloneVoiceTriggerSendsExistingDraftWithoutInsertingText() {
        val res = SendTriggerParser.parse(
            transcript = "Kirim aja!",
            autoSendEnabled = false,
            voiceTriggerEnabled = true
        )
        assertEquals("", res.text)
        assertTrue(res.shouldAutoSend)
        assertTrue(res.triggeredByVoice)
    }

    @Test
    fun doesNotStripWhenVoiceTriggerDisabled() {
        val res = SendTriggerParser.parse(
            transcript = "Tolong kirim sekarang.",
            autoSendEnabled = false,
            voiceTriggerEnabled = false
        )
        assertEquals("Tolong kirim sekarang.", res.text)
        assertFalse(res.shouldAutoSend)
        assertFalse(res.triggeredByVoice)
    }

    @Test
    fun respectsGlobalAutoSendWhenNoVoiceTriggerPresent() {
        val res = SendTriggerParser.parse(
            transcript = "Beli air mineral pas pulang gowes",
            autoSendEnabled = true,
            voiceTriggerEnabled = true
        )
        assertEquals("Beli air mineral pas pulang gowes", res.text)
        assertTrue(res.shouldAutoSend)
        assertFalse(res.triggeredByVoice)
    }

    @Test
    fun doesNotMatchPartialWordInsideAnotherWord() {
        val res = SendTriggerParser.parse(
            transcript = "Saya tidak kirimsekarang",
            autoSendEnabled = false,
            voiceTriggerEnabled = true
        )
        assertEquals("Saya tidak kirimsekarang", res.text)
        assertFalse(res.shouldAutoSend)
        assertFalse(res.triggeredByVoice)
    }
}
