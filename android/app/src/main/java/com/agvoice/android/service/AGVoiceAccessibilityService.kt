package com.agvoice.android.service

import android.accessibilityservice.AccessibilityService
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.graphics.Rect
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import com.agvoice.android.AGVoiceApplication
import com.agvoice.android.dictation.DeliveryResult
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlin.math.abs

/**
 * Tracks the active editable text field across apps so the Floating Pill can inject dictated
 * text directly at the cursor position (with clipboard-safe ACTION_PASTE fallback) and optionally
 * trigger Auto-Send / Auto-Enter for chat, AI agent, and task apps (WhatsApp, ChatGPT, Claude, TickTick, etc.).
 */
class AGVoiceAccessibilityService : AccessibilityService() {
    private val mainHandler = Handler(Looper.getMainLooper())

    @Volatile
    private var lastFocusedEditablePackage: String? = null

    override fun onServiceConnected() {
        super.onServiceConnected()
        instance = this
        _isConnected.value = true
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        val e = event ?: return
        val pkg = e.packageName?.toString()
        if (pkg == packageName) return

        if (e.eventType == AccessibilityEvent.TYPE_VIEW_FOCUSED ||
            e.eventType == AccessibilityEvent.TYPE_VIEW_CLICKED ||
            e.eventType == AccessibilityEvent.TYPE_VIEW_TEXT_SELECTION_CHANGED
        ) {
            val source = e.source
            if (source != null && source.isEditable) {
                lastFocusedEditablePackage = pkg
            }
        }
    }

    override fun onInterrupt() {
        // Nothing to interrupt
    }

    override fun onDestroy() {
        if (instance === this) {
            instance = null
        }
        _isConnected.value = false
        mainHandler.removeCallbacksAndMessages(null)
        super.onDestroy()
    }

    /**
     * Inserts transcribed text into the currently focused editable field across any app,
     * and optionally triggers Auto-Send (Send/Submit/Save button or IME Enter) after a brief UI settle delay.
     */
    fun injectTextAtCursor(text: String, autoSpace: Boolean, autoSend: Boolean): DeliveryResult {
        val node = findFocusedEditableNode()
        if (node == null) {
            // If user spoke a standalone send command ("kirim sekarang") with no focused node, still try clicking Send
            if (text.isEmpty() && autoSend) {
                return if (performAutoSendNow(inputBounds = null, targetPackage = lastFocusedEditablePackage)) {
                    DeliveryResult.SENT
                } else {
                    DeliveryResult.FAILED
                }
            }
            return DeliveryResult.FAILED
        }

        val inputBounds = Rect()
        node.getBoundsInScreen(inputBounds)
        val targetPackage = node.packageName?.toString() ?: lastFocusedEditablePackage

        if (text.isEmpty()) {
            if (autoSend) {
                val sent = performAutoSendNow(inputBounds, targetPackage)
                return if (sent) DeliveryResult.SENT else DeliveryResult.FAILED
            }
            return DeliveryResult.FAILED
        }

        val inserted = insertIntoNode(node, text, autoSpace)
        if (!inserted) {
            return DeliveryResult.FAILED
        }

        if (autoSend) {
            // Brief 140ms delay so apps like WhatsApp / ChatGPT / TickTick finish swapping
            // the mic icon into the active Send/Save button after text insertion.
            mainHandler.postDelayed({
                performAutoSendNow(inputBounds, targetPackage)
            }, AUTO_SEND_DELAY_MS)
            return DeliveryResult.SENT
        }

        return DeliveryResult.INSERTED
    }

    fun triggerAutoSendAfterDelay(delayMs: Long = AUTO_SEND_DELAY_MS) {
        val node = findFocusedEditableNode()
        val bounds = node?.let { Rect().also { r -> it.getBoundsInScreen(r) } }
        val pkg = node?.packageName?.toString() ?: lastFocusedEditablePackage
        mainHandler.postDelayed({
            performAutoSendNow(bounds, pkg)
        }, delayMs)
    }

    private fun insertIntoNode(node: AccessibilityNodeInfo, text: String, autoSpace: Boolean): Boolean {
        val clipboard = getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
        val previousClip = clipboard?.primaryClip
        val textToInsert = computeSpacedText(node, text, autoSpace)

        val canDirectSet = node.actionList.any { it.id == AccessibilityNodeInfo.ACTION_SET_TEXT } &&
            !isHintOnly(node)
        if (canDirectSet && tryInsertViaSetText(node, textToInsert)) {
            return true
        }

        if (clipboard != null) {
            clipboard.setPrimaryClip(ClipData.newPlainText("AGVoice", textToInsert))
            val pasted = node.performAction(AccessibilityNodeInfo.ACTION_PASTE)
            if (pasted) {
                if (previousClip != null) {
                    mainHandler.postDelayed({
                        try {
                            clipboard.setPrimaryClip(previousClip)
                        } catch (_: Exception) {
                        }
                    }, 450L)
                }
                return true
            }
        }

        return tryInsertViaSetText(node, textToInsert)
    }

    private fun performAutoSendNow(inputBounds: Rect?, targetPackage: String?): Boolean {
        // 1. Prefer clicking the explicit Send / Submit / Save button on screen (works reliably
        //    in WhatsApp, ChatGPT, Claude, Telegram, Slack, TickTick even when Enter inserts a newline).
        val bestSendButton = findBestSendButton(inputBounds, targetPackage)
        if (bestSendButton != null) {
            if (bestSendButton.performAction(AccessibilityNodeInfo.ACTION_CLICK)) {
                return true
            }
        }

        // 2. Fallback: Android 11+ ACTION_IME_ENTER on the focused editable field
        //    (great for single-line search bars, quick-add inputs, terminals, and web forms).
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val focused = findFocusedEditableNode()
            if (focused != null) {
                if (focused.performAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_IME_ENTER.id)) {
                    return true
                }
            }
        }

        return false
    }

    private data class ScoredNode(
        val node: AccessibilityNodeInfo,
        val score: Int
    )

    private fun findBestSendButton(inputBounds: Rect?, targetPackage: String?): AccessibilityNodeInfo? {
        val roots = collectSearchRoots(targetPackage)
        var best: ScoredNode? = null

        for (root in roots) {
            traverseForSendButton(root, inputBounds) { candidate ->
                val currentBest = best
                if (currentBest == null || candidate.score > currentBest.score) {
                    best = candidate
                }
            }
        }

        return best?.takeIf { it.score >= MIN_SEND_SCORE }?.node
    }

    private fun collectSearchRoots(targetPackage: String?): List<AccessibilityNodeInfo> {
        val result = mutableListOf<AccessibilityNodeInfo>()
        val active = rootInActiveWindow
        if (active != null && active.packageName?.toString() != packageName) {
            result.add(active)
        }
        val allWindows = windows ?: emptyList()
        for (w in allWindows) {
            val root = w.root ?: continue
            val pkg = root.packageName?.toString()
            if (pkg == packageName) continue
            if (targetPackage != null && pkg != targetPackage) continue
            if (result.none { it == root }) {
                result.add(root)
            }
        }
        return result
    }

    private fun traverseForSendButton(
        node: AccessibilityNodeInfo,
        inputBounds: Rect?,
        onCandidate: (ScoredNode) -> Unit
    ) {
        if (node.isVisibleToUser && node.isEnabled && node.isClickable && !node.isEditable) {
            val score = scoreSendCandidate(node, inputBounds)
            if (score >= MIN_SEND_SCORE) {
                onCandidate(ScoredNode(node, score))
            }
        }
        for (i in 0 until node.childCount) {
            val child = node.getChild(i) ?: continue
            traverseForSendButton(child, inputBounds, onCandidate)
        }
    }

    private fun scoreSendCandidate(node: AccessibilityNodeInfo, inputBounds: Rect?): Int {
        val desc = node.contentDescription?.toString()?.trim()?.lowercase().orEmpty()
        val text = node.text?.toString()?.trim()?.lowercase().orEmpty()
        val resIdFull = node.viewIdResourceName?.trim()?.lowercase().orEmpty()
        val resId = resIdFull.substringAfterLast('/', "")

        val combinedLabels = listOf(desc, text).filter { it.isNotEmpty() }
        val allSignals = "$desc $text $resId"

        // Hard reject buttons that are clearly NOT send/submit (mic, attach, cancel, delete, etc.)
        if (FORBIDDEN_TOKENS.any { token -> containsWordOrIdToken(allSignals, token) }) {
            return 0
        }

        var score = 0

        // Exact strong label matches (WhatsApp, Telegram, ChatGPT, Claude, Gemini, Slack)
        for (label in combinedLabels) {
            when {
                EXACT_SEND_LABELS.contains(label) -> score = maxOf(score, 110)
                STRONG_SEND_PREFIXES.any { label.startsWith(it) } -> score = maxOf(score, 95)
                EXACT_TASK_SAVE_LABELS.contains(label) -> score = maxOf(score, 75)
            }
        }

        // Resource ID matches (e.g. com.whatsapp:id/send, id/btn_send, id/composer_send, id/iv_send, id/save)
        if (resId.isNotEmpty()) {
            when {
                resId == "send" || resId.contains("send_btn") || resId.contains("btn_send") ||
                    resId.contains("send_button") || resId.contains("composer_send") ||
                    resId.contains("prompt_send") || resId.contains("iv_send") ||
                    resId.contains("submit") -> score = maxOf(score, 95)
                containsWordOrIdToken(resId, "send") -> score = maxOf(score, 80)
                resId.contains("add_task") || resId == "save" || resId.contains("btn_save") ||
                    resId.contains("iv_save") || resId.contains("confirm") -> score = maxOf(score, 65)
            }
        }

        if (score == 0) return 0

        // Spatial proximity bonus relative to the focused text input
        if (inputBounds != null && !inputBounds.isEmpty) {
            val btnBounds = Rect()
            node.getBoundsInScreen(btnBounds)
            if (!btnBounds.isEmpty) {
                val verticalOverlap = btnBounds.bottom >= inputBounds.top - 40 &&
                    btnBounds.top <= inputBounds.bottom + 40
                val isToTheRight = btnBounds.centerX() >= inputBounds.centerX()
                val verticalDistance = abs(btnBounds.centerY() - inputBounds.centerY())

                if (verticalOverlap && isToTheRight) {
                    score += 40
                } else if (verticalDistance <= 320) {
                    score += 20
                } else if (verticalDistance > 700) {
                    // Penalize distant buttons (e.g. unrelated toolbar buttons far away)
                    score -= 30
                }
            }
        }

        return score
    }

    private fun containsWordOrIdToken(haystack: String, token: String): Boolean {
        if (haystack.isBlank()) return false
        val parts = haystack.split(Regex("[^a-z0-9]+"))
        return parts.any { it == token }
    }

    private fun isHintOnly(node: AccessibilityNodeInfo): Boolean {
        val text = node.text?.toString().orEmpty()
        val hint = node.hintText?.toString().orEmpty()
        return node.isShowingHintText || (text.isNotEmpty() && text == hint)
    }

    private fun computeSpacedText(node: AccessibilityNodeInfo, text: String, autoSpace: Boolean): String {
        if (!autoSpace) return text
        if (isHintOnly(node)) return text
        val existing = node.text?.toString().orEmpty()
        if (existing.isEmpty()) return text

        val selStart = node.textSelectionStart
        val insertPos = if (selStart in 0..existing.length) selStart else existing.length
        if (insertPos <= 0) return text

        val charBefore = existing[insertPos - 1]
        return if (!charBefore.isWhitespace() && !text.startsWith(" ")) {
            " $text"
        } else {
            text
        }
    }

    private fun tryInsertViaSetText(node: AccessibilityNodeInfo, insertText: String): Boolean {
        val existing = if (isHintOnly(node)) "" else node.text?.toString().orEmpty()
        val rawStart = node.textSelectionStart
        val rawEnd = node.textSelectionEnd

        val start = if (rawStart in 0..existing.length) rawStart else existing.length
        val end = if (rawEnd in start..existing.length) rawEnd else start

        val updated = buildString {
            append(existing.substring(0, start))
            append(insertText)
            append(existing.substring(end))
        }

        val args = Bundle().apply {
            putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, updated)
        }
        val ok = node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)
        if (ok) {
            val newCursor = start + insertText.length
            val selArgs = Bundle().apply {
                putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_START_INT, newCursor)
                putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_END_INT, newCursor)
            }
            node.performAction(AccessibilityNodeInfo.ACTION_SET_SELECTION, selArgs)
        }
        return ok
    }

    private fun findFocusedEditableNode(): AccessibilityNodeInfo? {
        val direct = findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
        if (direct != null && direct.isEditable) {
            return direct
        }

        val allWindows = windows ?: emptyList()
        for (window in allWindows) {
            val root = window.root ?: continue
            if (root.packageName?.toString() == packageName) continue
            val focused = root.findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
            if (focused != null && focused.isEditable) {
                return focused
            }
        }

        val activeRoot = rootInActiveWindow
        if (activeRoot != null && activeRoot.packageName?.toString() != packageName) {
            findEditableDescendant(activeRoot, preferFocused = true)?.let { return it }
            findEditableDescendant(activeRoot, preferFocused = false)?.let { return it }
        }

        return null
    }

    private fun findEditableDescendant(
        node: AccessibilityNodeInfo,
        preferFocused: Boolean
    ): AccessibilityNodeInfo? {
        if (node.isEditable && (!preferFocused || node.isFocused)) {
            return node
        }
        for (i in 0 until node.childCount) {
            val child = node.getChild(i) ?: continue
            val found = findEditableDescendant(child, preferFocused)
            if (found != null) return found
        }
        return null
    }

    companion object {
        private const val AUTO_SEND_DELAY_MS = 140L
        private const val MIN_SEND_SCORE = 60

        private val EXACT_SEND_LABELS = setOf(
            "send",
            "send message",
            "send prompt",
            "send reply",
            "kirim",
            "kirim pesan",
            "submit",
            "post",
            "reply",
            "balas"
        )

        private val STRONG_SEND_PREFIXES = listOf(
            "send ",
            "kirim ",
            "submit "
        )

        private val EXACT_TASK_SAVE_LABELS = setOf(
            "save",
            "simpan",
            "add task",
            "tambah tugas",
            "tambah",
            "done",
            "selesai",
            "confirm"
        )

        private val FORBIDDEN_TOKENS = setOf(
            "mic", "microphone", "voice", "record", "audio", "dictate", "speech",
            "attach", "attachment", "camera", "gallery", "photo", "image", "video",
            "emoji", "sticker", "gif",
            "cancel", "batal", "close", "tutup", "delete", "hapus", "remove", "clear",
            "back", "kembali", "navigate", "menu", "more", "share", "bagikan",
            "copy", "salin", "edit", "stop", "pause"
        )

        @Volatile
        private var instance: AGVoiceAccessibilityService? = null

        private val _isConnected = MutableStateFlow(false)
        val isConnected: StateFlow<Boolean> = _isConnected.asStateFlow()

        fun injectText(text: String, autoSend: Boolean = false): DeliveryResult {
            val service = instance ?: return DeliveryResult.FAILED
            val autoSpace = AGVoiceApplication.instance.settings.autoSpaceEnabled
            return service.injectTextAtCursor(text, autoSpace, autoSend)
        }

        fun triggerAutoSend(delayMs: Long = AUTO_SEND_DELAY_MS): Boolean {
            val service = instance ?: return false
            service.triggerAutoSendAfterDelay(delayMs)
            return true
        }
    }
}
