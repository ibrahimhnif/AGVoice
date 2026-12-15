package com.agvoice.android.service

import android.accessibilityservice.AccessibilityService
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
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

/**
 * Tracks the active editable text field across apps so the Floating Pill can inject dictated
 * text directly at the cursor position (with clipboard-safe ACTION_PASTE fallback).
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
            if (source != null) {
                if (source.isEditable) {
                    lastFocusedEditablePackage = pkg
                }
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
        super.onDestroy()
    }

    /**
     * Inserts transcribed text into the currently focused editable field across any app.
     */
    fun injectTextAtCursor(text: String, autoSpace: Boolean): DeliveryResult {
        val node = findFocusedEditableNode() ?: return DeliveryResult.FAILED

        // Strategy 1: Clipboard-safe ACTION_PASTE preserves rich text, mentions, and cursor in WhatsApp/WebViews/ChatGPT
        val clipboard = getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
        val previousClip = clipboard?.primaryClip

        val textToInsert = computeSpacedText(node, text, autoSpace)

        // Try direct ACTION_SET_TEXT when we can cleanly compute cursor insertion and node supports it
        val canDirectSet = node.actionList.any { it.id == AccessibilityNodeInfo.ACTION_SET_TEXT } &&
            !isHintOnly(node)
        if (canDirectSet && tryInsertViaSetText(node, textToInsert)) {
            return DeliveryResult.INSERTED
        }

        // Fallback: Clipboard-safe ACTION_PASTE + restore previous clipboard after 450ms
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
                return DeliveryResult.INSERTED
            }
        }

        // Last resort: try ACTION_SET_TEXT even if hint check skipped it
        if (tryInsertViaSetText(node, textToInsert)) {
            return DeliveryResult.INSERTED
        }

        return DeliveryResult.FAILED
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
        // 1. Direct input focus query
        val direct = findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
        if (direct != null && direct.isEditable) {
            return direct
        }

        // 2. Search across interactive windows (skipping our own overlay window)
        val allWindows = windows ?: emptyList()
        for (window in allWindows) {
            val root = window.root ?: continue
            if (root.packageName?.toString() == packageName) continue
            val focused = root.findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
            if (focused != null && focused.isEditable) {
                return focused
            }
        }

        // 3. Active window root fallback: find any focused editable descendant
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
        @Volatile
        private var instance: AGVoiceAccessibilityService? = null

        private val _isConnected = MutableStateFlow(false)
        val isConnected: StateFlow<Boolean> = _isConnected.asStateFlow()

        fun injectText(text: String): DeliveryResult {
            val service = instance ?: return DeliveryResult.FAILED
            val autoSpace = AGVoiceApplication.instance.settings.autoSpaceEnabled
            return service.injectTextAtCursor(text, autoSpace)
        }
    }
}
